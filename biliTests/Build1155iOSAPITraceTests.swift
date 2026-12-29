import Foundation
import QuartzCore
import XCTest
import os

@testable import bili

final class Build1155iOSAPITraceTests: XCTestCase {
    private struct UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private final class StubPlayURLProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
        nonisolated(unsafe) static var asyncHandler:
            ((URLRequest, @escaping @Sendable (Result<(HTTPURLResponse, Data), Error>) -> Void) -> Void)?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            if let asyncHandler = Self.asyncHandler {
                let box = UncheckedSendableBox(value: self)
                asyncHandler(request) { result in
                    let proto = box.value
                    switch result {
                    case .success(let (response, data)):
                        proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                        proto.client?.urlProtocol(proto, didLoad: data)
                        proto.client?.urlProtocolDidFinishLoading(proto)
                    case .failure(let error):
                        proto.client?.urlProtocol(proto, didFailWithError: error)
                    }
                }
                return
            }
            do {
                guard let handler = Self.handler else { throw URLError(.badServerResponse) }
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
        override func stopLoading() {}
    }

    private actor AsyncBarrier {
        private var enteredContinuation: CheckedContinuation<Void, Never>?
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private var hasEntered = false
        private var isReleased = false

        func waitUntilEntered() async {
            if hasEntered { return }
            await withCheckedContinuation { continuation in
                enteredContinuation = continuation
            }
        }

        func enterAndWaitForRelease() async {
            hasEntered = true
            enteredContinuation?.resume()
            enteredContinuation = nil
            if isReleased { return }
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
        }

        func release() {
            isReleased = true
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubPlayURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makePlayableData(quality: Int = 80, marker: String = "trace-r2") -> PlayURLData {
        PlayURLData(
            code: 0,
            message: nil,
            durl: [.init(url: "https://upos-sz-mirrorcos.bilivideo.com/\(marker).mp4", backupURL: nil)],
            dash: nil,
            quality: quality,
            acceptQuality: [quality],
            acceptDescription: ["1080P"],
            supportFormats: [
                .init(
                    quality: quality,
                    format: "mp4",
                    newDescription: "1080P",
                    displayDescription: "1080P",
                    legacyDescription: nil,
                    superscript: nil,
                    codecs: ["avc1.640032"])
            ],
            lastPlayTime: nil,
            lastPlayCID: nil)
    }

    @MainActor
    private static func makeIsolatedAPIClient(session: URLSession) throws -> (BiliAPIClient, String) {
        let namespace = "cc.bili.tests.ios-api-trace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        let library = LibraryStore(userDefaults: defaults)
        library.setVideoCodecPreference(VideoCodecPreference.stored())
        library.setPrefersBackupAudioURL(PlaybackAudioURLPolicy.stored())
        let sessionStore = SessionStore(keychain: .inMemory(service: namespace))
        try sessionStore.saveLoginCookies([
            "DedeUserID": "998877",
            "SESSDATA": "secret-sessdata-should-never-leak",
            "bili_jct": "secret-csrf-token",
            "buvid3": "fixture-buvid3",
        ])
        let api = BiliAPIClient(
            session: session,
            sessionStore: sessionStore,
            libraryStore: library,
            homeRecommendDiagnosticsStore: .shared)
        return (api, namespace)
    }

    override func tearDown() {
        StubPlayURLProtocol.handler = nil
        StubPlayURLProtocol.asyncHandler = nil
        super.tearDown()
    }

    func testSingleHTTPExactMatchThroughRealTransport() async throws {
        let session = makeMockSession()
        StubPlayURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
            return (response, Data("{\"code\":0}".utf8))
        }

        let bvid = "BV1TraceSingle1"
        let cid = 445566
        let trace = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let req = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/player/wbi/playurl?bvid=\(bvid)&cid=\(cid)&qn=80")))
        let policy = BiliNetworkRetryPolicy(
            label: "test-single", attempts: 1, baseDelayNanoseconds: 0, maxDelayNanoseconds: 0, jitterNanoseconds: 0)

        let tapAt = CACurrentMediaTime() - 0.010
        let (_, _) = try await BiliPlayURLRequestTraceContext.$current.withValue(trace) {
            trace.recordCoordinatorOwnerRequest(bvid: bvid, cid: cid)
            return try await BiliNetworkRetry.data(session: session, request: req, policy: policy)
        }
        let snapshot = trace.snapshot()
        XCTAssertEqual(snapshot.matchedRequestCount, 1)
        XCTAssertEqual(snapshot.coordinatorOrigin, .ownerRequest)
        let resumeAt = try XCTUnwrap(snapshot.singleObservedOwnerHTTPResumeAt)
        let finishAt = try XCTUnwrap(snapshot.singleObservedOwnerHTTPFinishAt)
        XCTAssertGreaterThanOrEqual(finishAt, resumeAt)

        let fields = StartupPlayURLCandidateTrace(
            source: .foreground,
            rawResultAt: finishAt + 0.001,
            readyPublishedAt: nil,
            verifiedProofPassAt: nil,
            httpTrace: snapshot
        ).committedFields(tapAt: tapAt, variantSelectAt: finishAt + 0.002, adoptAt: finishAt + 0.003)

        XCTAssertEqual(fields["apiTraceSource"], "foreground")
        XCTAssertEqual(fields["apiObservedOwnerHTTPCount"], "1")
        XCTAssertNotEqual(fields["apiObservedOwnerHTTPResumeMs"], "unknown")
        XCTAssertNotEqual(fields["apiObservedOwnerHTTPFinishMs"], "unknown")
        XCTAssertEqual(fields["apiObservedOwnerHTTPEnvelopeStartMs"], "unknown")
        XCTAssertEqual(fields["apiObservedOwnerHTTPEnvelopeEndMs"], "unknown")
        for (k, v) in fields {
            XCTAssertFalse(v.contains("http"), "Field \(k) must never contain raw URLs: \(v)")
            XCTAssertFalse(v.contains("bilibili"), "Field \(k) must never contain hostnames: \(v)")
        }
    }

    func testActualWBIAdapterAndCoordinatorEmitOrderedOwnerStages() async throws {
        let session=makeMockSession()
        let (api,namespace)=try await MainActor.run{try Self.makeIsolatedAPIClient(session:session)}
        defer { UserDefaults(suiteName:namespace)?.removePersistentDomain(forName:namespace) }
        let bvid="BVWBIStage1157",cid=7265157,q=80
        let counts=OSAllocatedUnfairLock(initialState:0)
        StubPlayURLProtocol.handler={ request in
            let url=try XCTUnwrap(request.url)
            if url.path=="/x/web-interface/nav" {
                let resp=try XCTUnwrap(HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",headerFields:nil))
                let nav="""
                {"code":0,"data":{"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}
                """
                return(resp,Data(nav.utf8))
            }
            guard url.path=="/x/player/wbi/playurl" else{throw URLError(.unsupportedURL)}
            counts.withLock{$0+=1}
            let (response,body)=try Self.makePlayURLJSONResponse(for:url,marker:"wbi-owner-stages")
            // Force the existing detached decoder branch without changing media.
            return(response,body+Data(repeating:32,count:9_000))
        }
        let snapshot=api.requestSnapshot(purpose:.playback)
        let platform=snapshot.playbackStreamSourcePreference.cachePlatform
        let key=PlayURLCacheKey(bvid:bvid,cid:cid,requestedQuality:q,audioLanguage:"default",fnval:"4048",fnver:"0",
            platform:BiliAPIClient.playURLCachePlatform(platform,requestedQuality:q,isStartup:true),startupPage:nil)
        let scope=PlayURLCacheLoginScope(isLoggedIn:snapshot.isLoggedIn,userMID:snapshot.currentUserMID,
            guestModeEnabled:snapshot.guestModeEnabled,credentialVersion:snapshot.playbackCredentialVersion)
        let trace=BiliPlayURLRequestTraceContext(bvid:bvid,cid:cid)
        let result=try await BiliPlayURLRequestTraceContext.$current.withValue(trace) {
            try await api.fetchPlayURLWithPendingRequest(cacheKey:key,scope:scope,bvid:bvid,cid:cid,
                requestedQuality:q,source:"fixture",cachePlatform:platform,isStartup:true) {
                try await api.fetchPiliPlusStyleStartupPlayURL(bvid:bvid,cid:cid,requestedQuality:q)
            }
        }
        XCTAssertEqual(result.startupCIDBoundIdentity,.init(bvid:bvid,cid:cid))
        XCTAssertEqual(counts.withLock{$0},1)
        let snap=trace.snapshot()
        XCTAssertEqual(snap.coordinatorOrigin,.ownerRequest)
        XCTAssertEqual(snap.matchedRequestCount,1)
        let finish=try XCTUnwrap(snap.singleObservedOwnerHTTPFinishAt)
        let decodeStart=try XCTUnwrap(snap.singleOwnerDecodeStartAt)
        let decodeFinish=try XCTUnwrap(snap.singleOwnerDecodeFinishAt)
        let decode=try XCTUnwrap(snap.singleOwnerDecodeReturnedAt)
        let selected=try XCTUnwrap(snap.singleOwnerWBISelectionAt)
        let published=try XCTUnwrap(snap.singleOwnerCoordinatorPublishAt)
        let resumed=try XCTUnwrap(snap.singleOwnerCoordinatorResumeAt)
        XCTAssertGreaterThanOrEqual(decodeStart,finish)
        XCTAssertGreaterThanOrEqual(decodeFinish,decodeStart)
        XCTAssertGreaterThanOrEqual(decode,decodeFinish)
        XCTAssertGreaterThanOrEqual(selected,decode)
        XCTAssertGreaterThanOrEqual(published,selected)
        XCTAssertGreaterThanOrEqual(resumed,published)
    }

    func testDecodeObserverCoversInlineAndDetachedParserWithoutAddingRequests() async throws {
        struct Fixture:Decodable,Sendable {let code:Int}
        for padding in [0,9_000] {
            let stamps=OSAllocatedUnfairLock(initialState:[(Bool,Double)]())
            let body=Data("{\"code\":0}".utf8)+Data(repeating:32,count:padding)
            let result:Fixture=try await BiliAPIClient.decode(body,priority:URLSessionTask.highPriority,
                decodeObserver:{started,at in stamps.withLock{$0.append((started,at))}})
            XCTAssertEqual(result.code,0)
            let values=stamps.withLock{$0}
            XCTAssertEqual(values.map{$0.0},[true,false])
            XCTAssertGreaterThanOrEqual(values[1].1,values[0].1)
        }
    }

    func testOwnerDecodeSelectionPublishResumeRequireSingleExactHTTP() throws {
        let bvid="BVStageScope",cid=9771
        let request=URLRequest(url:try XCTUnwrap(URL(string:"https://api.bilibili.com/x/player/wbi/playurl?bvid=\(bvid)&cid=\(cid)")))
        let trace=BiliPlayURLRequestTraceContext(bvid:bvid,cid:cid)
        trace.recordCoordinatorOwnerRequest(bvid:bvid,cid:cid)
        let token=try XCTUnwrap(trace.beginResume(for:request,at:100))
        trace.recordFinish(token:token,succeeded:true,at:100.09)
        trace.recordOwnerStage(.coordinatorResume,bvid:bvid,cid:cid,at:100.10)
        trace.recordOwnerStage(.wbiSelection,bvid:bvid,cid:cid,at:100.10)
        XCTAssertNil(trace.snapshot().singleOwnerWBISelectionAt)
        let observe=try XCTUnwrap(trace.ownerDecodeObserver(for:request))
        observe(true,100.101);observe(false,100.109)
        trace.recordOwnerDecodeReturned(request,at:100.11)
        trace.recordOwnerStage(.wbiSelection,bvid:bvid,cid:cid+1,at:100.12)
        XCTAssertNil(trace.snapshot().singleOwnerWBISelectionAt)
        trace.recordOwnerStage(.wbiSelection,bvid:bvid,cid:cid,at:100.12)
        trace.recordOwnerStage(.coordinatorPublish,bvid:bvid,cid:cid,at:100.14)
        trace.recordOwnerStage(.coordinatorResume,bvid:bvid,cid:cid,at:100.15)
        let snap=trace.snapshot()
        XCTAssertEqual(snap.singleOwnerDecodeStartAt,100.101)
        XCTAssertEqual(snap.singleOwnerDecodeFinishAt,100.109)
        XCTAssertEqual(snap.singleOwnerDecodeReturnedAt,100.11)
        XCTAssertEqual(snap.singleOwnerWBISelectionAt,100.12)
        XCTAssertEqual(snap.singleOwnerCoordinatorPublishAt,100.14)
        XCTAssertEqual(snap.singleOwnerCoordinatorResumeAt,100.15)
        let fields=StartupPlayURLCandidateTrace(source:.foreground,rawResultAt:100.16,
            readyPublishedAt:nil,verifiedProofPassAt:nil,httpTrace:snap)
            .committedFields(tapAt:100,variantSelectAt:100.17,adoptAt:100.18)
        XCTAssertEqual(fields["apiObservedOwnerDecodeReturnedMs"],"110.0")
        XCTAssertEqual(fields["apiObservedOwnerCoordinatorResumeMs"],"150.0")
        trace.recordUnprovenPlayURLActivity()
        XCTAssertNil(trace.snapshot().singleOwnerDecodeStartAt)
        XCTAssertNil(trace.snapshot().singleOwnerDecodeFinishAt)
        XCTAssertNil(trace.snapshot().singleOwnerDecodeReturnedAt)
        XCTAssertNil(trace.snapshot().singleOwnerWBISelectionAt)
        XCTAssertNil(trace.snapshot().singleOwnerCoordinatorPublishAt)
        XCTAssertNil(trace.snapshot().singleOwnerCoordinatorResumeAt)
    }

    func testMultiRequestRaceRetryIncompleteFailedAndUnprovenLegsStayUnknown() async throws {
        let bvid = "BV1RaceRetry99"
        let cid = 778899
        let matchingReq = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/player/wbi/playurl?bvid=\(bvid)&cid=\(cid)&qn=80")))
        let fallbackReq = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&cid=\(cid)&qn=80")))
        let webpageReq = URLRequest(
            url: try XCTUnwrap(URL(string: "https://www.bilibili.com/video/\(bvid)/?p=1")))
        let pgcMissingBVIDReq = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/pgc/player/web/playurl?cid=\(cid)&ep_id=12345")))
        let wrongCIDReq = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/player/wbi/playurl?bvid=\(bvid)&cid=111111&qn=80")))
        let viewReq = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/web-interface/view?bvid=\(bvid)&cid=\(cid)")))

        // Identity matching rules: webpage BVID-only, PGC missing bvid, wrong CID, and /view must all reject.
        XCTAssertTrue(BiliPlayURLRequestTraceContext.matchesIdentity(matchingReq, bvid: bvid, cid: cid))
        XCTAssertTrue(BiliPlayURLRequestTraceContext.matchesIdentity(fallbackReq, bvid: bvid, cid: cid))
        XCTAssertFalse(BiliPlayURLRequestTraceContext.matchesIdentity(webpageReq, bvid: bvid, cid: cid))
        XCTAssertFalse(BiliPlayURLRequestTraceContext.matchesIdentity(pgcMissingBVIDReq, bvid: bvid, cid: cid))
        XCTAssertFalse(BiliPlayURLRequestTraceContext.matchesIdentity(wrongCIDReq, bvid: bvid, cid: cid))
        XCTAssertFalse(BiliPlayURLRequestTraceContext.matchesIdentity(viewReq, bvid: bvid, cid: cid))

        // 1) Concurrent 2-request race + late losing finish -> singleHTTP must stay nil/unknown, envelope kept.
        let raceTrace = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let t1 = try XCTUnwrap(raceTrace.beginResume(for: matchingReq, at: 100.010))
        let t2 = try XCTUnwrap(raceTrace.beginResume(for: fallbackReq, at: 100.025))
        raceTrace.recordFinish(token: t2, succeeded: true, at: 100.080)  // faster leg wins
        raceTrace.recordFinish(token: t1, succeeded: true, at: 100.140)  // late loser finishes later
        let raceSnap = raceTrace.snapshot()
        XCTAssertNil(raceSnap.singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(raceSnap.singleObservedOwnerHTTPFinishAt)
        XCTAssertEqual(raceSnap.matchedRequestCount, 2)
        XCTAssertEqual(raceSnap.envelopeStartAt, 100.010)
        XCTAssertEqual(raceSnap.envelopeEndAt, 100.140)

        let raceFields = StartupPlayURLCandidateTrace(
            source: .foreground, rawResultAt: 100.085, readyPublishedAt: nil,
            verifiedProofPassAt: nil, httpTrace: raceSnap
        ).committedFields(tapAt: 100.000, variantSelectAt: 100.090, adoptAt: 100.095)
        XCTAssertEqual(raceFields["apiObservedOwnerHTTPResumeMs"], "unknown")
        XCTAssertEqual(raceFields["apiObservedOwnerHTTPFinishMs"], "unknown")
        XCTAssertEqual(raceFields["apiObservedOwnerHTTPCount"], "2")
        XCTAssertEqual(raceFields["apiObservedOwnerHTTPEnvelopeStartMs"], "10.0")
        XCTAssertEqual(raceFields["apiObservedOwnerHTTPEnvelopeEndMs"], "140.0")

        // 2) Serial retry -> singleObservedOwnerHTTP must stay nil/unknown.
        let retryTrace = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let r1 = try XCTUnwrap(retryTrace.beginResume(for: matchingReq, at: 200.010))
        retryTrace.recordFinish(token: r1, succeeded: false, at: 200.040)
        let r2 = try XCTUnwrap(retryTrace.beginResume(for: matchingReq, at: 200.090))
        retryTrace.recordFinish(token: r2, succeeded: true, at: 200.130)
        let retrySnap = retryTrace.snapshot()
        XCTAssertNil(retrySnap.singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(retrySnap.singleObservedOwnerHTTPFinishAt)
        XCTAssertEqual(retrySnap.matchedRequestCount, 2)

        // 3) Single incomplete request (no finish callback yet) -> singleObservedOwnerHTTP nil.
        let incompleteTrace = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        _ = try XCTUnwrap(incompleteTrace.beginResume(for: matchingReq, at: 300.010))
        let incompleteSnap = incompleteTrace.snapshot()
        XCTAssertNil(incompleteSnap.singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(incompleteSnap.singleObservedOwnerHTTPFinishAt)
        XCTAssertEqual(incompleteSnap.matchedRequestCount, 1)

        // 4) Single failed HTTP request (HTTP 500 via real BiliNetworkRetry.data) -> singleObservedOwnerHTTP nil.
        let session = makeMockSession()
        StubPlayURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil))
            return (response, Data("error".utf8))
        }
        let failedTrace = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let oneAttempt = BiliNetworkRetryPolicy(
            label: "test-500", attempts: 1, baseDelayNanoseconds: 0, maxDelayNanoseconds: 0, jitterNanoseconds: 0)
        _ = try await BiliPlayURLRequestTraceContext.$current.withValue(failedTrace) {
            try await BiliNetworkRetry.data(session: session, request: matchingReq, policy: oneAttempt)
        }
        XCTAssertNil(failedTrace.snapshot().singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(failedTrace.snapshot().singleObservedOwnerHTTPFinishAt)

        // 5) Single matched WBI + webpage or unproven PGC activity -> singleObservedOwnerHTTP disqualified (unknown).
        let webpageMixed = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let wt = try XCTUnwrap(webpageMixed.beginResume(for: matchingReq, at: 400.010))
        webpageMixed.recordFinish(token: wt, succeeded: true, at: 400.050)
        webpageMixed.recordUnprovenPlayURLActivity()
        XCTAssertNil(webpageMixed.snapshot().singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(webpageMixed.snapshot().singleObservedOwnerHTTPFinishAt)

        let pgcMixed = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let pt = try XCTUnwrap(pgcMixed.beginResume(for: matchingReq, at: 500.010))
        pgcMixed.recordFinish(token: pt, succeeded: true, at: 500.050)
        XCTAssertNil(pgcMixed.beginResume(for: pgcMissingBVIDReq, at: 500.020))
        XCTAssertNil(pgcMixed.snapshot().singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(pgcMixed.snapshot().singleObservedOwnerHTTPFinishAt)

        // 6) Detached/coalesced task outside TaskLocal scope never contaminates caller trace.
        let unboundTrace = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        StubPlayURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
            return (response, Data("{\"code\":0}".utf8))
        }
        let detached = Task.detached {
            try await BiliNetworkRetry.data(session: session, request: matchingReq, policy: oneAttempt)
        }
        _ = try await BiliPlayURLRequestTraceContext.$current.withValue(unboundTrace) {
            try await detached.value
        }
        XCTAssertEqual(unboundTrace.snapshot().matchedRequestCount, 0)
        XCTAssertNil(unboundTrace.snapshot().singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(unboundTrace.snapshot().singleObservedOwnerHTTPFinishAt)
    }

    func testLowerReadCoalescerActualJoinAfterLosingWBI200MarksUnproven() async throws {
        let session = makeMockSession()
        let (api, namespace) = try await MainActor.run { try Self.makeIsolatedAPIClient(session: session) }
        defer { UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace) }

        let bvid = "BV1CoalJoinR3"
        let cid = 667788
        let wbiReq = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/player/wbi/playurl?bvid=\(bvid)&cid=\(cid)&qn=80")))
        let fallbackReq = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&cid=\(cid)&qn=80")))
        let unrelatedViewReq = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/web-interface/view?bvid=\(bvid)&cid=\(cid)")))

        let viewBarrier = AsyncBarrier()
        let fallbackBarrier = AsyncBarrier()
        let hitCounts = OSAllocatedUnfairLock(initialState: [String: Int]())

        StubPlayURLProtocol.asyncHandler = { request, finish in
            let path = request.url?.path ?? ""
            hitCounts.withLock { $0[path, default: 0] += 1 }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
            else {
                finish(.failure(URLError(.badServerResponse)))
                return
            }
            if path == "/x/player/playurl" {
                Task {
                    await fallbackBarrier.enterAndWaitForRelease()
                    finish(.success((response, Data("{\"code\":0,\"route\":\"fallback\"}".utf8))))
                }
            } else if path == "/x/web-interface/view" {
                Task {
                    await viewBarrier.enterAndWaitForRelease()
                    finish(.success((response, Data("{\"code\":0,\"route\":\"view\"}".utf8))))
                }
            } else {
                finish(.success((response, Data("{\"code\":0,\"route\":\"losing-wbi\"}".utf8))))
            }
        }

        let ownerCtx = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let foregroundCtx = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let tapAt = CACurrentMediaTime() - 0.010

        // 1) Foreground task observes a losing WBI HTTP 200 first.
        let losingWBI = try await BiliPlayURLRequestTraceContext.$current.withValue(foregroundCtx) {
            foregroundCtx.recordCoordinatorOwnerRequest(bvid: bvid, cid: cid)
            return try await api.readData(for: wbiReq, priority: URLSessionTask.highPriority, coalesceRead: true)
        }
        XCTAssertTrue(String(decoding: losingWBI, as: UTF8.self).contains("losing-wbi"))
        let beforeJoinSnap = foregroundCtx.snapshot()
        XCTAssertEqual(beforeJoinSnap.matchedRequestCount, 1)
        XCTAssertNotNil(beforeJoinSnap.singleObservedOwnerHTTPResumeAt)
        XCTAssertNotNil(beforeJoinSnap.singleObservedOwnerHTTPFinishAt)

        // 2) Joining an unrelated `/x/web-interface/view` read in `BiliReadRequestCoalescer`
        //    must NOT falsely taint `foregroundCtx`.
        let viewOwnerTask = Task {
            try await api.readData(for: unrelatedViewReq, priority: URLSessionTask.defaultPriority, coalesceRead: true)
        }
        await viewBarrier.waitUntilEntered()
        let viewJoinerTask = Task {
            try await BiliPlayURLRequestTraceContext.$current.withValue(foregroundCtx) {
                try await api.readData(for: unrelatedViewReq, priority: URLSessionTask.highPriority, coalesceRead: true)
            }
        }
        await Task.yield()
        try await Task.sleep(nanoseconds: 20_000_000)
        await viewBarrier.release()
        _ = try await viewOwnerTask.value
        _ = try await viewJoinerTask.value
        XCTAssertEqual(hitCounts.withLock { $0["/x/web-interface/view"] }, 1)
        XCTAssertNotNil(foregroundCtx.snapshot().singleObservedOwnerHTTPResumeAt)
        XCTAssertNotNil(foregroundCtx.snapshot().singleObservedOwnerHTTPFinishAt)

        // 3) Another owner starts the exact PlayURL fallback read under its own `@TaskLocal`.
        let fallbackOwnerTask = Task {
            try await BiliPlayURLRequestTraceContext.$current.withValue(ownerCtx) {
                ownerCtx.recordCoordinatorOwnerRequest(bvid: bvid, cid: cid)
                return try await api.readData(for: fallbackReq, priority: URLSessionTask.defaultPriority, coalesceRead: true)
            }
        }
        await fallbackBarrier.waitUntilEntered()

        // 4) Foreground task falls back to the same PlayURL read and ACTUALLY JOINS
        //    the lower `BiliReadRequestCoalescer` entry owned by `fallbackOwnerTask`.
        let fallbackJoinerTask = Task {
            try await BiliPlayURLRequestTraceContext.$current.withValue(foregroundCtx) {
                try await api.readData(for: fallbackReq, priority: URLSessionTask.highPriority, coalesceRead: true)
            }
        }
        await Task.yield()
        try await Task.sleep(nanoseconds: 20_000_000)
        await fallbackBarrier.release()

        let ownerFallbackData = try await fallbackOwnerTask.value
        let joinerFallbackData = try await fallbackJoinerTask.value
        XCTAssertEqual(ownerFallbackData, joinerFallbackData)
        // Proves actual lower coalescer join occurred (only 1 transport request, zero extra requests).
        XCTAssertEqual(hitCounts.withLock { $0["/x/player/playurl"] }, 1)

        // 5) Foreground context MUST NOT report the losing WBI HTTP 200 as a single observed owner HTTP.
        let afterJoinSnap = foregroundCtx.snapshot()
        XCTAssertEqual(afterJoinSnap.matchedRequestCount, 1)
        XCTAssertNil(afterJoinSnap.singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(afterJoinSnap.singleObservedOwnerHTTPFinishAt)

        let now = CACurrentMediaTime()
        let committed = StartupPlayURLCandidateTrace(
            source: .foreground,
            rawResultAt: now,
            readyPublishedAt: nil,
            verifiedProofPassAt: nil,
            httpTrace: afterJoinSnap
        ).committedFields(tapAt: tapAt, variantSelectAt: now + 0.001, adoptAt: now + 0.002)
        XCTAssertEqual(committed["apiObservedOwnerHTTPResumeMs"], "unknown")
        XCTAssertEqual(committed["apiObservedOwnerHTTPFinishMs"], "unknown")
        XCTAssertEqual(committed["apiObservedOwnerHTTPCount"], "1")
        // Separate coordinator / adoption markers remain intact.
        XCTAssertEqual(committed["apiTraceSource"], "foreground")
        XCTAssertNotEqual(committed["apiVariantSelectMs"], "unknown")
        XCTAssertNotEqual(committed["apiAdoptMs"], "unknown")

        // 6) Meanwhile, the real owner of the coalesced fallback request still observed its own single HTTP.
        let ownerSnap = ownerCtx.snapshot()
        XCTAssertEqual(ownerSnap.matchedRequestCount, 1)
        let ownerResume = try XCTUnwrap(ownerSnap.singleObservedOwnerHTTPResumeAt)
        let ownerFinish = try XCTUnwrap(ownerSnap.singleObservedOwnerHTTPFinishAt)
        XCTAssertGreaterThanOrEqual(ownerFinish, ownerResume)
    }

    func testRealCoordinatorPendingJoinAndExactMemoryProvenance() async throws {
        let session = makeMockSession()
        let (api, namespace) = try await MainActor.run { try Self.makeIsolatedAPIClient(session: session) }
        defer { UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace) }

        let bvid = "BV1CoordProve1"
        let cid = 334455
        let requestedQuality = 80
        let snapshot = api.requestSnapshot(purpose: .playback)
        let cachePlatform = snapshot.playbackStreamSourcePreference.cachePlatform
        let cacheKey = PlayURLCacheKey(
            bvid: bvid,
            cid: cid,
            requestedQuality: requestedQuality,
            audioLanguage: "default",
            fnval: "4048",
            fnver: "0",
            platform: BiliAPIClient.playURLCachePlatform(cachePlatform, requestedQuality: requestedQuality, isStartup: true),
            startupPage: nil)
        let scope = PlayURLCacheLoginScope(
            isLoggedIn: snapshot.isLoggedIn,
            userMID: snapshot.currentUserMID,
            guestModeEnabled: snapshot.guestModeEnabled,
            credentialVersion: snapshot.playbackCredentialVersion)

        let fixtureData = makePlayableData(quality: requestedQuality, marker: "coord-join")
        let barrier = AsyncBarrier()
        let ownerTrace = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let joinerTrace = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let matchingReq = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/player/wbi/playurl?bvid=\(bvid)&cid=\(cid)&qn=80")))
        StubPlayURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
            return (response, Data("{\"code\":0}".utf8))
        }
        let policy = BiliNetworkRetryPolicy(
            label: "coord-owner", attempts: 1, baseDelayNanoseconds: 0, maxDelayNanoseconds: 0, jitterNanoseconds: 0)

        let tapAt = CACurrentMediaTime() - 0.010

        // Owner enters real `fetchPlayURLWithPendingRequest` and suspends inside `operation`.
        let ownerTask = Task {
            try await BiliPlayURLRequestTraceContext.$current.withValue(ownerTrace) {
                try await api.fetchPlayURLWithPendingRequest(
                    cacheKey: cacheKey,
                    scope: scope,
                    bvid: bvid,
                    cid: cid,
                    requestedQuality: requestedQuality,
                    source: "startup",
                    cachePlatform: cachePlatform,
                    isStartup: true
                ) {
                    _ = try await BiliNetworkRetry.data(session: session, request: matchingReq, policy: policy)
                    await barrier.enterAndWaitForRelease()
                    return fixtureData
                }
            }
        }

        await barrier.waitUntilEntered()

        // Second foreground caller joins the live pending request in real `fetchPlayURLWithPendingRequest`.
        let joinerTask = Task {
            try await BiliPlayURLRequestTraceContext.$current.withValue(joinerTrace) {
                try await api.fetchPlayURLWithPendingRequest(
                    cacheKey: cacheKey,
                    scope: scope,
                    bvid: bvid,
                    cid: cid,
                    requestedQuality: requestedQuality,
                    source: "startup",
                    cachePlatform: cachePlatform,
                    isStartup: true
                ) {
                    XCTFail("Joiner must coalesce onto existing pending task instead of executing operation")
                    return fixtureData
                }
            }
        }

        // Release the owner after giving joiner a turn to enter `awaitPendingPlayURLRequest`.
        await Task.yield()
        try await Task.sleep(nanoseconds: 25_000_000)
        await barrier.release()

        let ownerResult = try await ownerTask.value
        let joinerResult = try await joinerTask.value
        XCTAssertEqual(ownerResult.quality, requestedQuality)
        XCTAssertEqual(joinerResult.quality, requestedQuality)

        let ownerSnap = ownerTrace.snapshot()
        XCTAssertEqual(ownerSnap.coordinatorOrigin, .ownerRequest)
        XCTAssertEqual(ownerSnap.matchedRequestCount, 1)
        XCTAssertNotNil(ownerSnap.singleObservedOwnerHTTPResumeAt)
        XCTAssertNotNil(ownerSnap.singleObservedOwnerHTTPFinishAt)

        let joinerSnap = joinerTrace.snapshot()
        XCTAssertEqual(joinerSnap.coordinatorOrigin, .pendingJoin)
        XCTAssertEqual(joinerSnap.matchedRequestCount, 0)
        XCTAssertNil(joinerSnap.singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(joinerSnap.singleObservedOwnerHTTPFinishAt)
        let joinBegin = try XCTUnwrap(joinerSnap.coordinatorPendingJoinBeginAt)
        let joinEnd = try XCTUnwrap(joinerSnap.coordinatorPendingJoinEndAt)
        XCTAssertGreaterThanOrEqual(joinEnd, joinBegin)

        // Verify `fromForegroundPayload` classifies pending join as `.pending`, NOT `.foreground`.
        let dummyScope = VideoPreloadCenter.ScopeToken(
            accountScope: "acct", scopeGeneration: 0, networkEpoch: 1, cdnKey: "auto",
            codecKey: VideoCodecPreference.auto.rawValue, streamSource: .web,
            prefersBackupAudioURL: false, excludeBiliMCDN: false,
            networkProtocolKey: "auto", networkClass: "wifi",
            requiresHardwareDecode: true, usesCellularCompatibility: false)
        let dummyContext = VideoDetailCacheApplyContext(
            playbackScope: PlaybackSourceContextScope(accountScope: "acct", networkGeneration: 1),
            preferredQuality: requestedQuality, targetQuality: requestedQuality,
            manuallySelected: false, manuallySelectedQuality: nil,
            effectiveCDNKey: "auto", codecKey: VideoCodecPreference.auto.rawValue,
            networkProtocolKey: "auto", prefersBackupAudioURL: false, loadStartedAt: nil)
        let dummyOwner = PlayURLLoadOwner(
            bvid: bvid, cid: cid, page: nil, context: dummyContext, generation: 1, loadID: 1)

        let joinerPayload = ScopedPlayURLPayload(
            data: joinerResult, owner: dummyOwner, scopeToken: dummyScope, httpTrace: joinerSnap)
        let joinerCandidate = StartupPlayURLCandidateTrace.fromForegroundPayload(
            joinerPayload, rawResultAt: joinEnd + 0.001)
        XCTAssertEqual(joinerCandidate.source, .pending)
        let joinerFields = joinerCandidate.committedFields(
            tapAt: tapAt, variantSelectAt: joinEnd + 0.002, adoptAt: joinEnd + 0.003)
        XCTAssertEqual(joinerFields["apiTraceSource"], "pending")
        XCTAssertEqual(joinerFields["apiObservedOwnerHTTPResumeMs"], "unknown")
        XCTAssertEqual(joinerFields["apiObservedOwnerHTTPFinishMs"], "unknown")
        XCTAssertNotEqual(joinerFields["apiCoordinatorPendingJoinBeginMs"], "unknown")
        XCTAssertNotEqual(joinerFields["apiCoordinatorPendingJoinEndMs"], "unknown")

        // Now real `fetchStartupPlayURL` must hit `playURLCache` (`exactMemory`) without network IO.
        StubPlayURLProtocol.handler = { _ in
            XCTFail("exactMemory hit must not trigger any network request")
            throw URLError(.notConnectedToInternet)
        }
        let memoryTrace = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let memoryResult = try await BiliPlayURLRequestTraceContext.$current.withValue(memoryTrace) {
            try await api.fetchStartupPlayURL(
                bvid: bvid, cid: cid, page: nil, preferredQuality: requestedQuality,
                requestSource: .foreground, allowsWebpageFallback: false)
        }
        XCTAssertEqual(memoryResult.quality, requestedQuality)
        let memorySnap = memoryTrace.snapshot()
        XCTAssertEqual(memorySnap.coordinatorOrigin, .exactMemory)
        XCTAssertEqual(memorySnap.matchedRequestCount, 0)
        XCTAssertNil(memorySnap.singleObservedOwnerHTTPResumeAt)
        XCTAssertNil(memorySnap.singleObservedOwnerHTTPFinishAt)

        let memoryPayload = ScopedPlayURLPayload(
            data: memoryResult, owner: dummyOwner, scopeToken: dummyScope, httpTrace: memorySnap)
        let memoryCandidate = StartupPlayURLCandidateTrace.fromForegroundPayload(
            memoryPayload, rawResultAt: CACurrentMediaTime())
        XCTAssertEqual(memoryCandidate.source, .cacheReady)
        let memoryFields = memoryCandidate.committedFields(
            tapAt: tapAt, variantSelectAt: CACurrentMediaTime() + 0.001, adoptAt: CACurrentMediaTime() + 0.002)
        XCTAssertEqual(memoryFields["apiTraceSource"], "cacheReady")
        XCTAssertEqual(memoryFields["apiObservedOwnerHTTPResumeMs"], "unknown")
        XCTAssertEqual(memoryFields["apiObservedOwnerHTTPFinishMs"], "unknown")
    }

    @MainActor
    func testAtomicCommitOverwritesRejectedCacheCandidateAndFallbackClearsStaleFlags() throws {
        var now = 1000.000
        var emitted: [[String: String]] = []
        let center = NotificationCenter()
        let notificationCount = OSAllocatedUnfairLock(initialState: 0)
        let observer = center.addObserver(
            forName: StartupTapMeasurementLedger.snapshotDidChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount.withLock { $0 += 1 }
        }
        defer { center.removeObserver(observer) }

        let ledger = StartupTapMeasurementLedger(
            clock: { now },
            eventSink: { emitted.append($0) },
            notificationCenter: center)

        let ownerID = UUID()
        let bvid = "BV1AtomicCommit1"
        let cid = 556677
        let tap = try XCTUnwrap(ledger.begin(bvid: bvid, cid: cid, source: "feed", at: now, ownerID: ownerID))
        _ = try XCTUnwrap(ledger.claim(bvid: bvid, cid: cid, at: now + 0.002, ownerID: ownerID, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.bind(tap, bvid: bvid, cid: cid))
        let baselineNotifications = notificationCount.withLock { $0 }

        // Record attempt-level cache lookup evidence (separate from chosen candidate).
        now = 1000.015
        ledger.recordPlayURLTrace(tap, bvid: bvid, cid: cid, values: [
            "apiActorScopeAcquiredMs": StartupTapMeasurementLedger.formatTraceOffset(1000.010, since: tap.at),
            "apiCacheLookupEnterMs": StartupTapMeasurementLedger.formatTraceOffset(1000.011, since: tap.at),
            "apiCacheLookupExitMs": StartupTapMeasurementLedger.formatTraceOffset(1000.014, since: tap.at),
        ])
        XCTAssertEqual(notificationCount.withLock { $0 }, baselineNotifications, "recordPlayURLTrace must not fire extra UI notifications")

        // Candidate #1 (cacheReady) is prepared locally and fails final validation -> NEVER published to ledger.
        let rejectedCacheCandidate = StartupPlayURLCandidateTrace(
            source: .cacheReady,
            rawResultAt: 1000.014,
            readyPublishedAt: 1000.005,
            verifiedProofPassAt: 1000.0145,
            httpTrace: nil)
        _ = rejectedCacheCandidate  // stays local, never committed

        // Candidate #2 (foreground single HTTP) commits atomically via overwriteExisting: true.
        let fgHTTP = BiliPlayURLRequestTraceContext(bvid: bvid, cid: cid)
        let req = URLRequest(
            url: try XCTUnwrap(
                URL(string: "https://api.bilibili.com/x/player/wbi/playurl?bvid=\(bvid)&cid=\(cid)&qn=80")))
        fgHTTP.recordCoordinatorOwnerRequest(bvid: bvid, cid: cid)
        let tok = try XCTUnwrap(fgHTTP.beginResume(for: req, at: 1000.020))
        fgHTTP.recordFinish(token: tok, succeeded: true, at: 1000.120)
        let fgCandidate = StartupPlayURLCandidateTrace(
            source: .foreground,
            rawResultAt: 1000.125,
            readyPublishedAt: nil,
            verifiedProofPassAt: nil,
            httpTrace: fgHTTP.snapshot())
        ledger.recordPlayURLTrace(
            tap, bvid: bvid, cid: cid,
            values: fgCandidate.committedFields(tapAt: tap.at, variantSelectAt: 1000.128, adoptAt: 1000.130),
            overwriteExisting: true)

        // Now simulate a recovery/empty fallback commit on the same tap: must clear all prior candidate fields!
        ledger.recordPlayURLTrace(
            tap, bvid: bvid, cid: cid,
            values: StartupPlayURLCandidateTrace.fallbackFields(
                tapAt: tap.at, variantSelectAt: 1000.220, adoptAt: 1000.225),
            overwriteExisting: true)
        XCTAssertEqual(notificationCount.withLock { $0 }, baselineNotifications, "recordPlayURLTrace must emit zero extra notifications")

        // Complete attempt to inspect emitted `startupTapV1` dictionary.
        let attemptID = try XCTUnwrap(ledger.beginAttempt(tap, bvid: bvid))
        now = 1000.260
        ledger.complete(tap, attempt: attemptID, presentedAt: 1000.260, armedAt: 1000.240, observedAt: 1000.250)

        let qualified = try XCTUnwrap(emitted.last)
        // Attempt-level lookup timestamps survived untouched.
        XCTAssertEqual(qualified["apiActorScopeAcquiredMs"], "10.0")
        XCTAssertEqual(qualified["apiCacheLookupEnterMs"], "11.0")
        XCTAssertEqual(qualified["apiCacheLookupExitMs"], "14.0")
        // Stale candidate-specific fields from foreground were cleanly wiped by fallbackFields overwrite.
        XCTAssertEqual(qualified["apiTraceSource"], "unknown")
        XCTAssertEqual(qualified["apiRawResultMs"], "unknown")
        XCTAssertEqual(qualified["apiObservedOwnerHTTPResumeMs"], "unknown")
        XCTAssertEqual(qualified["apiObservedOwnerHTTPFinishMs"], "unknown")
        XCTAssertEqual(qualified["apiObservedOwnerHTTPCount"], "unknown")
        XCTAssertEqual(qualified["apiReadyPublishMs"], "unknown")
        XCTAssertEqual(qualified["apiReadyPublishRelation"], "unknown")
        XCTAssertEqual(qualified["apiVerifiedProofPassMs"], "unknown")
        XCTAssertEqual(qualified["apiCoordinatorPendingJoinBeginMs"], "unknown")
        XCTAssertEqual(qualified["apiCoordinatorPendingJoinEndMs"], "unknown")
        // Final fallback variant select & adopt timestamps recorded accurately.
        XCTAssertEqual(qualified["apiVariantSelectMs"], "220.0")
        XCTAssertEqual(qualified["apiAdoptMs"], "225.0")
        // Zero PII/URL/header leakage.
        for (k, v) in qualified {
            XCTAssertFalse(v.contains("http"), "Emitted \(k) leaked URL: \(v)")
            XCTAssertFalse(v.contains("SESSDATA"), "Emitted \(k) leaked cookie: \(v)")
            XCTAssertFalse(v.contains("998877"), "Emitted \(k) leaked MID: \(v)")
        }
    }

    @MainActor
    func testLedgerPlayURLTraceFencesScopeCIDBVIDExpiryAndStaleResult() throws {
        var now = 2000.000
        var emitted: [[String: String]] = []
        let ledger = StartupTapMeasurementLedger(clock: { now }, eventSink: { emitted.append($0) })
        let ownerID = UUID()

        // Invalid offset formatting guards
        XCTAssertEqual(StartupTapMeasurementLedger.formatTraceOffset(nil, since: now), "unknown")
        XCTAssertEqual(StartupTapMeasurementLedger.formatTraceOffset(now - 0.001, since: now), "unknown")
        XCTAssertEqual(StartupTapMeasurementLedger.formatTraceOffset(now + 31.0, since: now), "unknown")
        XCTAssertEqual(StartupTapMeasurementLedger.formatTraceOffset(.nan, since: now), "unknown")
        XCTAssertEqual(StartupTapMeasurementLedger.formatTraceOffset(now + 0.042, since: now), "42.0")

        // Unclaimed tap must ignore trace writes.
        let unclaimed = try XCTUnwrap(ledger.begin(bvid: "BV1FenceA", cid: 101, source: "feed", at: now, ownerID: ownerID))
        ledger.recordPlayURLTrace(unclaimed, bvid: "BV1FenceA", cid: 101, values: ["apiTraceSource": "foreground"])

        // Claim & bind tap1, then mismatch BVID & CID must be ignored.
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1FenceA", cid: 101, at: now + 0.001, ownerID: ownerID, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.bind(unclaimed, bvid: "BV1FenceA", cid: 101))
        ledger.recordPlayURLTrace(unclaimed, bvid: "BV1Wrong", cid: 101, values: ["apiTraceSource": "foreground"])
        ledger.recordPlayURLTrace(unclaimed, bvid: "BV1FenceA", cid: 999, values: ["apiTraceSource": "foreground"])

        // Supersede tap1 with tap2 (advance monotonic `now` before begin/bind!).
        now += 0.050
        let tap2 = try XCTUnwrap(ledger.begin(bvid: "BV1FenceB", cid: 202, source: "feed", at: now, ownerID: ownerID))
        now += 0.002
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1FenceB", cid: 202, at: now, ownerID: ownerID, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.bind(tap2, bvid: "BV1FenceB", cid: 202))

        // Stale write targeting superseded tap1 must be ignored.
        ledger.recordPlayURLTrace(unclaimed, bvid: "BV1FenceA", cid: 101, values: ["apiTraceSource": "cacheReady"])

        // Valid write on tap2 succeeds.
        ledger.recordPlayURLTrace(tap2, bvid: "BV1FenceB", cid: 202, values: ["apiTraceSource": "foreground"])
        let attempt2 = try XCTUnwrap(ledger.beginAttempt(tap2, bvid: "BV1FenceB"))
        now += 0.030
        ledger.complete(tap2, attempt: attempt2, presentedAt: now, armedAt: now - 0.015, observedAt: now - 0.005)
        let emittedTap2 = try XCTUnwrap(emitted.last)
        XCTAssertEqual(emittedTap2["apiTraceSource"], "foreground")
        XCTAssertEqual(emittedTap2["bvid"], "BV1FenceB")

        // Expired tap (>30s) must retire and ignore late trace writes.
        now += 1.0
        let tap3 = try XCTUnwrap(ledger.begin(bvid: "BV1Expired", cid: 303, source: "feed", at: now, ownerID: ownerID))
        _ = try XCTUnwrap(ledger.claim(bvid: "BV1Expired", cid: 303, at: now + 0.001, ownerID: ownerID, targetOwnerID: ownerID))
        XCTAssertTrue(ledger.bind(tap3, bvid: "BV1Expired", cid: 303))
        now += 31.0
        ledger.recordPlayURLTrace(tap3, bvid: "BV1Expired", cid: 303, values: ["apiTraceSource": "foreground"])
        let expiredEvent = try XCTUnwrap(emitted.last)
        XCTAssertEqual(expiredEvent["reason"], "measurementExpired")
        XCTAssertNil(expiredEvent["apiTraceSource"])
    }

    func testCombinedForegroundCacheAdmissionUsesOneScopeSnapshotAndPreservesReceipts() async throws {
        let epochReads = OSAllocatedUnfairLock(initialState: 0)
        let center = VideoPreloadCenter(networkEpochProvider: {
            epochReads.withLock { $0 += 1 }
            return 42
        })
        let scope = await center.currentScopeToken(accountScope:"fixture-combined-A",cdnPreference:.automatic)
        let context = VideoDetailCacheApplyContext(
            playbackScope:.init(accountScope:scope.accountScope,networkGeneration:scope.networkEpoch),
            preferredQuality:80,targetQuality:80,manuallySelected:false,manuallySelectedQuality:nil,
            effectiveCDNKey:scope.cdnKey,codecKey:scope.codecKey,networkProtocolKey:scope.networkProtocolKey,
            prefersBackupAudioURL:scope.prefersBackupAudioURL,loadStartedAt:nil)
        let bvid = "BV1ScopeCombined", cid = 8081
        let coldBefore = epochReads.withLock { $0 }
        let cold = await center.foregroundStartupCacheAdmission(for:bvid,cid:cid,page:nil,context:context,
            cdnPreference:.automatic,usesStartupCache:true,maximumPendingWait:0)
        XCTAssertEqual(epochReads.withLock { $0 } - coldBefore,1,
            "The actual cold broker turn must read network scope once, not once per projection.")
        XCTAssertEqual(cold.scope,scope)
        XCTAssertEqual(cold.lookup?.pendingDisposition,"miss")
        XCTAssertNil(cold.lookup?.pendingReceipt)
        XCTAssertNil(cold.lookup?.playableReceipt)
        XCTAssertLessThanOrEqual(cold.scopeEnterAt,cold.scopeExitAt)
        XCTAssertLessThanOrEqual(cold.scopeExitAt,try XCTUnwrap(cold.cacheEnterAt))
        XCTAssertLessThanOrEqual(try XCTUnwrap(cold.cacheEnterAt),try XCTUnwrap(cold.cacheExitAt))

        let media = makePlayableData(quality:80,marker:"scope-combined")
        await center.store(media,bvid:bvid,cid:cid,page:nil,preferredQuality:80,cdnPreference:.automatic,
            warmsMedia:false,scopeToken:scope)
        let originalLookup = await center.startupPlayURLCacheLookup(for:bvid,cid:cid,page:nil,
            preferredQuality:80,maximumPendingWait:0,scopeToken:scope)
        let readyBefore = epochReads.withLock { $0 }
        let ready = await center.foregroundStartupCacheAdmission(for:bvid,cid:cid,page:nil,context:context,
            cdnPreference:.automatic,usesStartupCache:true,maximumPendingWait:0)
        XCTAssertEqual(epochReads.withLock { $0 } - readyBefore,1)
        XCTAssertEqual(ready.lookup?.pendingDisposition,"ready")
        let receipt = try XCTUnwrap(ready.lookup?.pendingReceipt)
        XCTAssertEqual(receipt, originalLookup.pendingReceipt)
        XCTAssertEqual(ready.lookup?.playableReceipt, originalLookup.playableReceipt)
        XCTAssertEqual(receipt.lookupIdentity,.init(bvid:bvid,cid:cid,page:nil))
        let reopened = await center.reopenStartupPlayURL(receipt,expected:receipt.lookupIdentity)
        XCTAssertNotNil(reopened)
        let wrongCID = await center.foregroundStartupCacheAdmission(for:bvid,cid:cid+1,page:nil,context:context,
            cdnPreference:.automatic,usesStartupCache:true,maximumPendingWait:0)
        XCTAssertEqual(wrongCID.lookup?.pendingDisposition,"miss")

        let disabled = await center.foregroundStartupCacheAdmission(for:bvid,cid:cid,page:nil,context:context,
            cdnPreference:.automatic,usesStartupCache:false,maximumPendingWait:0)
        XCTAssertEqual(disabled.scope,scope)
        XCTAssertNil(disabled.lookup)
        XCTAssertNil(disabled.cacheEnterAt)
        let scopeB = await center.bindAuthoritativeAccountScope("fixture-combined-B")
        let stale = await center.foregroundStartupCacheAdmission(for:bvid,cid:cid,page:nil,context:context,
            cdnPreference:.automatic,usesStartupCache:true,maximumPendingWait:0)
        XCTAssertEqual(stale.scope,scopeB,"A stale foreground consumer cannot bind the authoritative actor back to A.")
        XCTAssertNil(stale.lookup)
        let old = await center.reopenStartupPlayURL(receipt,expected:receipt.lookupIdentity)
        XCTAssertNil(old)
    }

    func testPreloadCenterLookupCapturesCacheReadyPublishedAtAndRejectsScopeMismatch() async throws {
        let center = VideoPreloadCenter(networkEpochProvider: { 42 })
        let scopeA = await center.currentScopeToken(accountScope: "acct-A")
        let data = makePlayableData(quality: 80, marker: "preload-ready")
        let beforeStore = CACurrentMediaTime()
        await center.store(
            data,
            bvid: "BV1PreloadHit",
            cid: 8080,
            page: nil,
            preferredQuality: 80,
            warmsMedia: false,
            scopeToken: scopeA)
        let afterStore = CACurrentMediaTime()

        let hit = await center.startupPlayURLCacheLookup(
            for: "BV1PreloadHit",
            cid: 8080,
            page: nil,
            preferredQuality: 80,
            maximumPendingWait: 0,
            scopeToken: scopeA)
        XCTAssertEqual(hit.pendingDisposition, "ready")
        XCTAssertNotNil(hit.pendingOrCached)
        let publishedAt = try XCTUnwrap(hit.pendingPublishedAt)
        XCTAssertGreaterThanOrEqual(publishedAt, beforeStore)
        XCTAssertLessThanOrEqual(publishedAt, afterStore)

        // Switching authoritative account scope invalidates scopeA lookups.
        let scopeB = await center.bindAuthoritativeAccountScope("acct-B")
        XCTAssertNotEqual(scopeA, scopeB)
        let mismatch = await center.startupPlayURLCacheLookup(
            for: "BV1PreloadHit",
            cid: 8080,
            page: nil,
            preferredQuality: 80,
            maximumPendingWait: 0,
            scopeToken: scopeA)
        XCTAssertNil(mismatch.pendingOrCached)
        XCTAssertEqual(mismatch.pendingDisposition, "unknown")
        XCTAssertNil(mismatch.pendingPublishedAt)
    }

    @MainActor
    private static func makeIsolatedVideoDetailVM(
        session: URLSession,
        bvid: String,
        pages: [(cid: Int, page: Int)],
        startupRouteMeasurement:StartupRouteMeasurementReceipt?=nil,
        explicitCID:Int?=nil
    ) throws -> (VideoDetailViewModel, SessionStore, String) {
        let namespace = "cc.bili.tests.ios-trace-bind.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: namespace))
        let library = LibraryStore(userDefaults: defaults)
        library.setVideoCodecPreference(VideoCodecPreference.stored())
        library.setPrefersBackupAudioURL(PlaybackAudioURLPolicy.stored())
        let sessionStore = SessionStore(keychain: .inMemory(service: namespace))
        try sessionStore.saveLoginCookies([
            "DedeUserID": "998877",
            "SESSDATA": "secret-sessdata-should-never-leak",
            "bili_jct": "secret-csrf-token",
            "buvid3": "fixture-buvid3",
        ])
        let api = BiliAPIClient(
            session: session,
            sessionStore: sessionStore,
            libraryStore: library,
            homeRecommendDiagnosticsStore: .shared)
        let firstCID = try XCTUnwrap(pages.first?.cid)
        let pagesJSON = pages.map { "{\"cid\":\($0.cid),\"page\":\($0.page),\"part\":\"P\($0.page)\",\"duration\":300}" }
            .joined(separator: ",")
        let videoJSON = """
            {"bvid":"\(bvid)","title":"TraceBindFixture","cid":\(firstCID),"aid":506,"duration":300,"pages":[\(pagesJSON)]}
            """
        let video = try JSONDecoder.bili.decode(VideoItem.self, from: Data(videoJSON.utf8))
        let vm = VideoDetailViewModel(
            seedVideo: video,
            api: api,
            libraryStore: library,
            sessionStore: sessionStore,
            sponsorBlockService: .shared,
            playbackOptions:VideoDetailPlaybackOptions(initialSelectedPageCID:explicitCID),
            startupRouteMeasurement:startupRouteMeasurement)
        return (vm, sessionStore, namespace)
    }

    @MainActor
    private static func parseLatestStartupTapEvent(
        bvid: String,
        tapID: UUID,
        phase: String
    ) -> [String: String]? {
        let tapToken = "tapID=\(tapID.uuidString)"
        let phaseToken = "phase=\(phase)"
        for event in PlayerPerformanceStore.shared.events.reversed() {
            guard event.kind == .manifestStage, event.metricsID == bvid, let message = event.message else { continue }
            let tokens = message.split(separator: " ").map(String.init)
            guard tokens.contains("event=startupTapV1"),
                  tokens.contains(tapToken),
                  tokens.contains(phaseToken)
            else { continue }
            var map: [String: String] = [:]
            for token in tokens {
                guard let eq = token.firstIndex(of: "=") else { continue }
                let key = String(token[..<eq])
                let value = String(token[token.index(after: eq)...])
                map[key] = value
            }
            return map
        }
        return nil
    }

    private static func makePlayURLJSONResponse(
        for url: URL,
        marker: String,
        lastPlayCID: Int? = nil,
        lastPlayTimeMs: Int? = nil
    ) throws -> (HTTPURLResponse, Data) {
        let response = try XCTUnwrap(
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
        let lastCIDField = lastPlayCID.map { ",\"last_play_cid\":\($0)" } ?? ""
        let lastTimeField = lastPlayTimeMs.map { ",\"last_play_time\":\($0)" } ?? ""
        let body = """
            {"code":0,"message":"0","data":{"quality":80,"accept_quality":[80],"accept_description":["1080P"],"durl":[{"url":"https://upos-sz-mirrorcos.bilivideo.com/\(marker).mp4"}],"support_formats":[{"quality":80,"format":"mp4","new_description":"1080P","display_desc":"1080P","codecs":["avc1.640032"]}]\(lastCIDField)\(lastTimeField)}}
            """
        return (response, Data(body.utf8))
    }

    @MainActor
    func testRealVMInitUsesExactRootRouteReceiptNotGlobalPhysicalTap() throws {
        let ledger=StartupTapMeasurementLedger.shared
        let bvid="BVRouteVM1156",root=UUID(),cidA=44643111101,cidB=44643111102
        let physical=try XCTUnwrap(ledger.begin(bvid:bvid,cid:cidB,source:"homeCard"))
        defer { ledger.invalidate(physical,reason:"fixtureCleanup");ledger.clearSnapshot(ownerID:root) }
        let a=ledger.admitRoute(bvid:bvid,expectedCID:cidA,initialCID:cidA,at:CACurrentMediaTime(),
            ownerID:root,action:nil,measure:true)
        let b=ledger.admitRoute(bvid:bvid,expectedCID:cidB,initialCID:cidB,at:CACurrentMediaTime(),
            ownerID:root,action:nil,measure:true)
        let session=makeMockSession(),pages=[(cid:cidA,page:1),(cid:cidB,page:2)]
        let (vmA,_,nsA)=try Self.makeIsolatedVideoDetailVM(session:session,bvid:bvid,pages:pages,
            startupRouteMeasurement:a,explicitCID:cidA)
        defer { vmA.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot:true);UserDefaults(suiteName:nsA)?.removePersistentDomain(forName:nsA) }
        XCTAssertEqual(vmA.selectedCID,cidA)
        XCTAssertNil(vmA.startupTapIntent,"late destination cannot consume newer route or global physical receipt")
        let (vmB,_,nsB)=try Self.makeIsolatedVideoDetailVM(session:session,bvid:bvid,pages:pages,
            startupRouteMeasurement:b,explicitCID:cidB)
        defer { vmB.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot:true);UserDefaults(suiteName:nsB)?.removePersistentDomain(forName:nsB) }
        XCTAssertEqual(vmB.selectedCID,cidB)
        XCTAssertEqual(vmB.startupTapIntent?.id,b.measurementID)
        XCTAssertEqual(vmB.startupTapIntent?.measurementOnly,true)
        XCTAssertNotEqual(vmB.startupTapIntent?.id,physical.id)
        let (duplicate,_,nsDup)=try Self.makeIsolatedVideoDetailVM(session:session,bvid:bvid,pages:pages,
            startupRouteMeasurement:b,explicitCID:cidB)
        defer { duplicate.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot:true);UserDefaults(suiteName:nsDup)?.removePersistentDomain(forName:nsDup) }
        XCTAssertNil(duplicate.startupTapIntent)
    }

    @MainActor
    func testUnboundClaimedTapThroughRealVMLoadToPlayerBindEmitsPlayURLTrace() async throws {
        let session = makeMockSession()
        let bvid = "BV1UnboundT1"
        let cid = 44643123344
        let (vm, _, namespace) = try Self.makeIsolatedVideoDetailVM(
            session: session, bvid: bvid, pages: [(cid: cid, page: 1)])
        defer {
            vm.stopAndClearStablePlayer()
            vm.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
            UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace)
        }
        _ = await VideoPreloadCenter.shared.currentScopeToken(
            accountScope: vm.currentPlaybackSourceContextScope().accountScope,
            cdnPreference: vm.libraryStore.effectivePlaybackCDNPreference)

        StubPlayURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let path = url.path
            if path == "/x/web-interface/nav" {
                let resp = try XCTUnwrap(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
                let nav = """
                    {"code":0,"data":{"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}
                    """
                return (resp, Data(nav.utf8))
            }
            if path == "/x/player/wbi/playurl" || path == "/x/player/playurl" {
                return try Self.makePlayURLJSONResponse(for: url, marker: "unbound-real-vm")
            }
            let resp = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
            return (resp, Data("{\"code\":0,\"data\":{\"last_play_time\":0,\"last_play_cid\":0}}".utf8))
        }

        // Start a real UNBOUND tap (cid == nil, NO manual ledger.bind call!).
        let ledger = StartupTapMeasurementLedger.shared
        let tap = try XCTUnwrap(
            ledger.begin(bvid: bvid, cid: nil, source: "autoColdSearchRow", ownerID: vm.startupDiagnosticsOwnerID))
        let claimed = try XCTUnwrap(
            ledger.claim(bvid: bvid, cid: nil, ownerID: vm.startupDiagnosticsOwnerID))
        XCTAssertEqual(claimed.id, tap.id)
        vm.startupTapIntent = claimed
        vm.activeDiagnosticsTapID = claimed.id

        // Direct ledger trace write while unbound MUST still be rejected (no loosened recordMatchesIdentity!).
        ledger.recordPlayURLTrace(
            claimed, bvid: bvid, cid: cid,
            values: ["apiTraceSource": "cacheReady", "apiScopeAcquiredMs": "0.1"],
            overwriteExisting: true)

        // Drive REAL VideoDetailViewModel.loadPlayURL() -> applyPlayURLDataResult -> makeStablePlayerViewModel -> bind!
        await vm.loadPlayURL()

        XCTAssertNotNil(vm.stablePlayerViewModel, "Real player VM must be created and bind CID")
        XCTAssertNil(vm.pendingStartupPlayURLTrace, "Staged trace must be cleared after authoritative bind commit")

        // Now complete an attempt on the same bound tap to emit the real `startupTapV1` line.
        let attempt = try XCTUnwrap(ledger.beginAttempt(claimed, bvid: bvid))
        let now = CACurrentMediaTime()
        ledger.complete(claimed, attempt: attempt, presentedAt: now, armedAt: now - 0.01, observedAt: now)

        let emitted = try XCTUnwrap(
            Self.parseLatestStartupTapEvent(bvid: bvid, tapID: claimed.id, phase: "qualifiedDrawable"),
            "Expected real startupTapV1 qualifiedDrawable emission in PlayerPerformanceStore")
        XCTAssertEqual(emitted["bvid"], bvid)
        XCTAssertEqual(emitted["cid"], String(cid))
        XCTAssertEqual(emitted["apiTraceSource"], "foreground")
        XCTAssertEqual(emitted["apiObservedOwnerHTTPCount"], "1")
        for key in [
            "apiScopeAcquiredMs",
            "apiScopeCacheCallMs",
            "apiScopeActorEnterMs",
            "apiScopeActorExitMs",
            "apiCacheActorEnterMs",
            "apiCacheActorExitMs",
            "apiScopeCacheReturnedMs",
            "apiObservedOwnerHTTPResumeMs",
            "apiObservedOwnerHTTPFinishMs",
            "apiRawResultMs",
            "apiVariantSelectMs",
            "apiAdoptMs",
        ] {
            let val = try XCTUnwrap(emitted[key], "Missing \(key) in emitted startupTapV1")
            XCTAssertNotEqual(val, "unknown", "\(key) should be measured on real unbound VM->player bind path")
        }
        XCTAssertEqual(emitted["apiScopeAcquiredBasis"],"combinedActorReturn")
        let jointMarkers = try ["apiScopeCacheCallMs","apiScopeActorEnterMs","apiScopeActorExitMs",
            "apiCacheActorEnterMs","apiCacheActorExitMs","apiScopeCacheReturnedMs"].map {
            try XCTUnwrap(Double(try XCTUnwrap(emitted[$0])), "Expected actual timestamp: "+$0)
        }
        XCTAssertEqual(jointMarkers,jointMarkers.sorted(),"Caller/actor timing must use the same monotonic clock.")
        XCTAssertEqual(emitted["apiScopeAcquiredMs"],emitted["apiScopeCacheReturnedMs"])
        XCTAssertNil(emitted["apiCacheLookupEnterMs"],"Legacy caller-side interval cannot be reused for actor-local timing.")
        XCTAssertNil(emitted["apiCacheLookupExitMs"])
        for (k, v) in emitted {
            XCTAssertFalse(v.contains("http"), "Emitted \(k) leaked URL: \(v)")
            XCTAssertFalse(v.contains("SESSDATA"), "Emitted \(k) leaked cookie: \(v)")
            XCTAssertFalse(v.contains("998877"), "Emitted \(k) leaked MID: \(v)")
        }
    }

    @MainActor
    func testStagedPlayURLTraceDiscardedOnAccountScopeChangeCIDRedirectAndResume() async throws {
        // 1) Stale account scope change before player bind MUST discard staged trace.
        do {
            let session = makeMockSession()
            let bvid = "BV1AcctScope1"
            let cid = 8801
            let (vm, sessionStore, namespace) = try Self.makeIsolatedVideoDetailVM(
                session: session, bvid: bvid, pages: [(cid: cid, page: 1)])
            defer {
                vm.stopAndClearStablePlayer()
                vm.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
                UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace)
            }

            let ledger = StartupTapMeasurementLedger.shared
            _ = try XCTUnwrap(
                ledger.begin(bvid: bvid, cid: nil, source: "autoColdSearchRow", ownerID: vm.startupDiagnosticsOwnerID))
            let claimed = try XCTUnwrap(
                ledger.claim(bvid: bvid, cid: nil, ownerID: vm.startupDiagnosticsOwnerID))
            vm.startupTapIntent = claimed
            vm.activeDiagnosticsTapID = claimed.id
            let loadID = try XCTUnwrap(vm.playURLLoadCoordinator.begin(entryIntent: .newOpen))
            let loadStartedAt = CACurrentMediaTime()
            vm.playURLLoadStartTime = loadStartedAt
            let oldScope = vm.currentPlaybackSourceContextScope()
            let data = makePlayableData(quality: 80, marker: "acct-change")
            let variant = try XCTUnwrap(vm.playVariants(from: data).first)
            vm.currentPlayURLData = data
            vm.playVariants = [variant]
            vm.selectedPlayVariant = variant
            vm.lastPlayURLSource = "network"

            vm.stagePendingStartupPlayURLTrace(
                bvid: bvid, cid: cid, loadID: loadID, loadStartedAt: loadStartedAt,
                playURLGeneration: vm.startupPlayURLGeneration, playbackScope: oldScope,
                isCandidateCommit: false
            ) { _ in ["apiScopeAcquiredMs": "12.0"] }
            vm.stagePendingStartupPlayURLTrace(
                bvid: bvid, cid: cid, loadID: loadID, loadStartedAt: loadStartedAt,
                playURLGeneration: vm.startupPlayURLGeneration, playbackScope: oldScope,
                isCandidateCommit: true
            ) { _ in ["apiTraceSource": "foreground", "apiObservedOwnerHTTPResumeMs": "50.0"] }
            XCTAssertNotNil(vm.pendingStartupPlayURLTrace)

            // Switch account BEFORE player creation & authoritative CID bind.
            try sessionStore.saveLoginCookies([
                "DedeUserID": "222333",
                "SESSDATA": "other-account-sessdata",
                "bili_jct": "other-csrf",
                "buvid3": "fixture-buvid3",
            ])
            XCTAssertNotEqual(vm.currentPlaybackSourceContextScope(), oldScope)

            vm.updateStablePlayerViewModelIfNeeded(shouldResumePlayback: false)
            XCTAssertNil(vm.pendingStartupPlayURLTrace, "Account-mismatched staged trace must be discarded on bind")

            let attempt = try XCTUnwrap(ledger.beginAttempt(claimed, bvid: bvid))
            let now = CACurrentMediaTime()
            ledger.complete(claimed, attempt: attempt, presentedAt: now, armedAt: now - 0.01, observedAt: now)
            let emitted = try XCTUnwrap(
                Self.parseLatestStartupTapEvent(bvid: bvid, tapID: claimed.id, phase: "qualifiedDrawable"))
            XCTAssertNil(emitted["apiScopeAcquiredMs"])
            XCTAssertNil(emitted["apiTraceSource"])
            XCTAssertNil(emitted["apiObservedOwnerHTTPResumeMs"])
        }

        // 2) Real history CID redirect during VM loadPlayURL() MUST discard old CID's staged trace and tap.
        do {
            let session = makeMockSession()
            let bvid = "BV1CIDRedir1"
            let initialCID = 8801
            let redirectedCID = 8802
            let (vm, _, namespace) = try Self.makeIsolatedVideoDetailVM(
                session: session, bvid: bvid, pages: [(cid: initialCID, page: 1), (cid: redirectedCID, page: 2)])
            defer {
                vm.stopAndClearStablePlayer()
                vm.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
                UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace)
            }

            StubPlayURLProtocol.handler = { request in
                let url = try XCTUnwrap(request.url)
                let path = url.path
                if path == "/x/web-interface/nav" {
                    let resp = try XCTUnwrap(
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
                    let nav = """
                        {"code":0,"data":{"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}
                        """
                    return (resp, Data(nav.utf8))
                }
                if path == "/x/player/wbi/playurl" || path == "/x/player/playurl" {
                    let query = url.query ?? ""
                    if query.contains("cid=\(initialCID)") {
                        return try Self.makePlayURLJSONResponse(
                            for: url, marker: "redir-from-8801", lastPlayCID: redirectedCID, lastPlayTimeMs: 0)
                    }
                    return try Self.makePlayURLJSONResponse(for: url, marker: "redir-to-8802")
                }
                let resp = try XCTUnwrap(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
                return (resp, Data("{\"code\":0,\"data\":{\"last_play_time\":0,\"last_play_cid\":0}}".utf8))
            }

            let ledger = StartupTapMeasurementLedger.shared
            _ = try XCTUnwrap(
                ledger.begin(bvid: bvid, cid: nil, source: "autoColdSearchRow", ownerID: vm.startupDiagnosticsOwnerID))
            let claimed = try XCTUnwrap(
                ledger.claim(bvid: bvid, cid: nil, ownerID: vm.startupDiagnosticsOwnerID))
            vm.startupTapIntent = claimed
            vm.activeDiagnosticsTapID = claimed.id

            await vm.loadPlayURL()

            XCTAssertEqual(vm.selectedCID, redirectedCID)
            XCTAssertNil(vm.startupTapIntent, "CID redirect must invalidate original startup tap")
            XCTAssertNil(vm.pendingStartupPlayURLTrace, "CID redirect must discard staged trace from old CID")
            XCTAssertNil(ledger.snapshot(ownerID: vm.startupDiagnosticsOwnerID, tapID: claimed.id, bvid: bvid, cid: redirectedCID))
        }

        // 3) Resume exclusion (resumeTime > 0.25) MUST discard staged trace BEFORE merge.
        do {
            let session = makeMockSession()
            let bvid = "BV1ResumeEx1"
            let cid = 8803
            let (vm, _, namespace) = try Self.makeIsolatedVideoDetailVM(
                session: session, bvid: bvid, pages: [(cid: cid, page: 1)])
            defer {
                vm.stopAndClearStablePlayer()
                vm.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
                UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace)
            }

            let ledger = StartupTapMeasurementLedger.shared
            _ = try XCTUnwrap(
                ledger.begin(bvid: bvid, cid: nil, source: "autoColdSearchRow", ownerID: vm.startupDiagnosticsOwnerID))
            let claimed = try XCTUnwrap(
                ledger.claim(bvid: bvid, cid: nil, ownerID: vm.startupDiagnosticsOwnerID))
            vm.startupTapIntent = claimed
            vm.activeDiagnosticsTapID = claimed.id
            let loadID = try XCTUnwrap(vm.playURLLoadCoordinator.begin(entryIntent: .newOpen))
            let loadStartedAt = CACurrentMediaTime()
            vm.playURLLoadStartTime = loadStartedAt
            let scope = vm.currentPlaybackSourceContextScope()
            let data = makePlayableData(quality: 80, marker: "resume-excl")
            let variant = try XCTUnwrap(vm.playVariants(from: data).first)
            vm.currentPlayURLData = data
            vm.playVariants = [variant]
            vm.selectedPlayVariant = variant
            vm.lastPlayURLSource = "network"

            vm.stagePendingStartupPlayURLTrace(
                bvid: bvid, cid: cid, loadID: loadID, loadStartedAt: loadStartedAt,
                playURLGeneration: vm.startupPlayURLGeneration, playbackScope: scope,
                isCandidateCommit: true
            ) { _ in ["apiTraceSource": "foreground", "apiAdoptMs": "123.0"] }
            XCTAssertNotNil(vm.pendingStartupPlayURLTrace)

            vm.updateStablePlayerViewModelIfNeeded(resumeTimeOverride: 42.0, shouldResumePlayback: false)

            // The same authoritative staged trace is consumed into a passive resume
            // attempt, not discarded or represented as a cold qualified drawable.
            XCTAssertNil(vm.pendingStartupPlayURLTrace)
            XCTAssertEqual(vm.startupTapIntent?.id, claimed.id)
            let pendingResume = try XCTUnwrap(
                ledger.snapshot(ownerID: vm.startupDiagnosticsOwnerID, tapID: claimed.id, bvid: bvid, cid: cid))
            let attemptID = try XCTUnwrap(pendingResume.attemptID)
            XCTAssertEqual(pendingResume.initialTargetSeconds, 42)
            XCTAssertEqual(pendingResume.attemptTargetSeconds, 42)
            XCTAssertNil(pendingResume.qualifiedDrawableMs)
            XCTAssertNil(pendingResume.resumeFrameMs)
            XCTAssertNil(Self.parseLatestStartupTapEvent(bvid: bvid, tapID: claimed.id, phase: "qualifiedDrawable"))
            XCTAssertNil(Self.parseLatestStartupTapEvent(bvid: bvid, tapID: claimed.id, phase: "unknown"))

            // Exercise the actual passive native frame recorder with the existing
            // attempt identity; do not create or qualify a second attempt.
            ledger.recordResumeFrame(
                StartupResumeMeasurement(tap: claimed, owner: vm.startupDiagnosticsOwnerID,
                    cid: cid, attempt: attemptID, target: 42),
                source: .mpvEngine)
            let measuredResume = try XCTUnwrap(
                ledger.snapshot(ownerID: vm.startupDiagnosticsOwnerID, tapID: claimed.id, bvid: bvid, cid: cid,
                    attemptID: attemptID))
            XCTAssertEqual(measuredResume.totalEvidenceKind, .resumeUnqualifiedFrame)
            XCTAssertEqual(measuredResume.resumeFrameSource, .mpvEngine)
            XCTAssertNotNil(measuredResume.totalMs)
            XCTAssertNil(measuredResume.qualifiedDrawableMs)
            XCTAssertFalse(measuredResume.isResumeExcluded)
            let raw = try XCTUnwrap(
                Self.parseLatestStartupTapEvent(bvid: bvid, tapID: claimed.id, phase: "resumeUnqualifiedFrame"))
            XCTAssertEqual(raw["cohort"], "resume")
            XCTAssertEqual(raw["attemptID"], attemptID.uuidString)
            XCTAssertEqual(raw["targetLandingVerified"], "false")
            XCTAssertEqual(raw["apiTraceSource"], "foreground")
            XCTAssertEqual(raw["apiAdoptMs"], "123.0")
            XCTAssertNil(Self.parseLatestStartupTapEvent(bvid: bvid, tapID: claimed.id, phase: "qualifiedDrawable"))
        }
    }

    @MainActor
    func testStagedPlayURLTraceDiscardedOnFailureExplicitSeekAndStaleGeneration() throws {
        let session = makeMockSession()
        let bvid = "BV1FailSeek1"
        let cid = 8804
        let (vm, _, namespace) = try Self.makeIsolatedVideoDetailVM(
            session: session, bvid: bvid, pages: [(cid: cid, page: 1)])
        defer {
            vm.stopAndClearStablePlayer()
            vm.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
            UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace)
        }

        let ledger = StartupTapMeasurementLedger.shared
        _ = try XCTUnwrap(
            ledger.begin(bvid: bvid, cid: nil, source: "autoColdSearchRow", ownerID: vm.startupDiagnosticsOwnerID))
        let claimed = try XCTUnwrap(
            ledger.claim(bvid: bvid, cid: nil, ownerID: vm.startupDiagnosticsOwnerID))
        vm.startupTapIntent = claimed
        vm.activeDiagnosticsTapID = claimed.id
        let loadID = try XCTUnwrap(vm.playURLLoadCoordinator.begin(entryIntent: .newOpen))
        let loadStartedAt = CACurrentMediaTime()
        vm.playURLLoadStartTime = loadStartedAt
        let scope = vm.currentPlaybackSourceContextScope()
        let gen = vm.startupPlayURLGeneration

        vm.stagePendingStartupPlayURLTrace(
            bvid: bvid, cid: cid, loadID: loadID, loadStartedAt: loadStartedAt,
            playURLGeneration: gen, playbackScope: scope, isCandidateCommit: false
        ) { _ in ["apiScopeAcquiredMs": "15.0"] }
        XCTAssertEqual(vm.pendingStartupPlayURLTrace?.attemptFields["apiScopeAcquiredMs"], "15.0")

        // Stale loadID / wrong generation must NOT overwrite live staged trace.
        vm.stagePendingStartupPlayURLTrace(
            bvid: bvid, cid: cid, loadID: loadID + 99, loadStartedAt: loadStartedAt,
            playURLGeneration: gen, playbackScope: scope, isCandidateCommit: true
        ) { _ in ["apiTraceSource": "cacheReady"] }
        vm.stagePendingStartupPlayURLTrace(
            bvid: bvid, cid: cid, loadID: loadID, loadStartedAt: loadStartedAt,
            playURLGeneration: gen + 1, playbackScope: scope, isCandidateCommit: true
        ) { _ in ["apiTraceSource": "cacheReady"] }
        XCTAssertTrue(vm.pendingStartupPlayURLTrace?.candidateFields.isEmpty == true)

        // Failure discards staged trace immediately.
        vm.playURLState = .failed("networkFailed")
        XCTAssertNil(vm.pendingStartupPlayURLTrace)

        // Explicit seek on player discards uncommitted staged trace and invalidates tap.
        let data = makePlayableData(quality: 80, marker: "seek-clear")
        let variant = try XCTUnwrap(vm.playVariants(from: data).first)
        vm.currentPlayURLData = data
        vm.playVariants = [variant]
        vm.selectedPlayVariant = variant
        vm.lastPlayURLSource = "network"
        vm.startupTapIntent = nil
        vm.updateStablePlayerViewModelIfNeeded(shouldResumePlayback: false)
        let player = try XCTUnwrap(vm.stablePlayerViewModel)
        _ = try XCTUnwrap(
            ledger.begin(bvid: bvid, cid: nil, source: "autoColdSearchRow", ownerID: vm.startupDiagnosticsOwnerID))
        let claimed2 = try XCTUnwrap(
            ledger.claim(bvid: bvid, cid: nil, ownerID: vm.startupDiagnosticsOwnerID))
        vm.startupTapIntent = claimed2
        vm.activeDiagnosticsTapID = claimed2.id
        let loadID2 = try XCTUnwrap(vm.playURLLoadCoordinator.begin(entryIntent: .newOpen))
        let loadStartedAt2 = CACurrentMediaTime()
        vm.playURLLoadStartTime = loadStartedAt2
        vm.stagePendingStartupPlayURLTrace(
            bvid: bvid, cid: cid, loadID: loadID2, loadStartedAt: loadStartedAt2,
            playURLGeneration: vm.startupPlayURLGeneration, playbackScope: vm.currentPlaybackSourceContextScope(),
            isCandidateCommit: true
        ) { _ in ["apiTraceSource": "foreground"] }
        XCTAssertNotNil(vm.pendingStartupPlayURLTrace)

        player.playbackClock.update(time: 12.0, force: true, isExplicitSeek: true)
        XCTAssertNil(vm.pendingStartupPlayURLTrace, "Explicit seek must discard staged trace")
        XCTAssertNil(vm.startupTapIntent)
    }

    @MainActor
    func testSameTapCacheToNetworkRecoveryFreezesFirstLoadPlayURLTrace() async throws {
        let session = makeMockSession()
        let bvid = "BV1SameTapR1"
        let cid = 44643123345
        let (vm, _, namespace) = try Self.makeIsolatedVideoDetailVM(
            session: session, bvid: bvid, pages: [(cid: cid, page: 1)])
        defer {
            vm.stopAndClearStablePlayer()
            vm.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot: true)
            UserDefaults(suiteName: namespace)?.removePersistentDomain(forName: namespace)
        }

        let scopeToken = await VideoPreloadCenter.shared.currentScopeToken(
            accountScope: vm.currentPlaybackSourceContextScope().accountScope,
            cdnPreference: vm.libraryStore.effectivePlaybackCDNPreference)
        let preferredQ = vm.adaptiveStartupPreferredQuality ?? 80
        let cachedData = makePlayableData(quality: preferredQ, marker: "first-load-cache")
        await VideoPreloadCenter.shared.store(
            cachedData,
            bvid: bvid,
            cid: cid,
            page: 1,
            preferredQuality: preferredQ,
            warmsMedia: false,
            scopeToken: scopeToken)

        StubPlayURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            let path = url.path
            if path == "/x/web-interface/nav" {
                let resp = try XCTUnwrap(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
                let nav = """
                    {"code":0,"data":{"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}
                    """
                return (resp, Data(nav.utf8))
            }
            if path == "/x/player/wbi/playurl" || path == "/x/player/playurl" {
                return try Self.makePlayURLJSONResponse(for: url, marker: "recovery-network")
            }
            let resp = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
            return (resp, Data("{\"code\":0,\"data\":{\"last_play_time\":0,\"last_play_cid\":0}}".utf8))
        }

        // 1) Real UNBOUND tap -> Load #1 hits cacheReady and binds player CID authoritatively.
        let ledger = StartupTapMeasurementLedger.shared
        _ = try XCTUnwrap(
            ledger.begin(bvid: bvid, cid: nil, source: "autoColdSearchRow", ownerID: vm.startupDiagnosticsOwnerID))
        let claimed = try XCTUnwrap(
            ledger.claim(bvid: bvid, cid: nil, ownerID: vm.startupDiagnosticsOwnerID))
        vm.startupTapIntent = claimed
        vm.activeDiagnosticsTapID = claimed.id

        await vm.loadPlayURL()

        XCTAssertNotNil(vm.stablePlayerViewModel)
        XCTAssertEqual(vm.committedStartupPlayURLTraceTapID, claimed.id, "First authoritative bind must freeze first-load trace")
        XCTAssertNil(vm.pendingStartupPlayURLTrace)
        let firstLoadSource = try XCTUnwrap(vm.lastPlayURLSource)
        XCTAssertTrue(
            firstLoadSource == "pendingCache" || firstLoadSource == "playableCache" || firstLoadSource == "cache",
            "Expected first load to come from cache, got \(firstLoadSource)")

        // 2) Attempt 1 fails on the same tap; recovery reloads via network on the EXACT SAME tap.
        let attempt1 = try XCTUnwrap(ledger.beginAttempt(claimed, bvid: bvid))
        ledger.recordAttemptFailure(claimed, bvid: bvid, cid: cid, attempt: attempt1, reason: "loadCommandFailed(-5)")
        vm.stopAndClearStablePlayer()

        await vm.loadPlayURL(entryIntent: .recovery)

        XCTAssertNotNil(vm.stablePlayerViewModel)
        XCTAssertEqual(vm.lastPlayURLSource, "network", "Recovery load must complete from network")
        XCTAssertNil(vm.pendingStartupPlayURLTrace, "Frozen tap must not stage or retain recovery trace")

        // 3) Attempt 2 completes -> emitted startupTapV1 MUST preserve Load #1's cacheReady trace (NO hybrid overwrite!).
        let attempt2 = try XCTUnwrap(ledger.beginAttempt(claimed, bvid: bvid))
        let now = CACurrentMediaTime()
        ledger.complete(claimed, attempt: attempt2, presentedAt: now, armedAt: now - 0.01, observedAt: now)

        let emitted = try XCTUnwrap(
            Self.parseLatestStartupTapEvent(bvid: bvid, tapID: claimed.id, phase: "qualifiedDrawable"))
        XCTAssertEqual(emitted["apiTraceSource"], "cacheReady", "Same-tap recovery must NOT overwrite first-load cacheReady trace")
        XCTAssertEqual(emitted["apiObservedOwnerHTTPResumeMs"], "unknown", "Recovery HTTP must NOT contaminate first-load cache trace")
        XCTAssertEqual(emitted["apiObservedOwnerHTTPFinishMs"], "unknown")
        XCTAssertEqual(emitted["apiObservedOwnerHTTPCount"], "unknown")
        XCTAssertEqual(emitted["playURLSource"], firstLoadSource)
        XCTAssertEqual(emitted["latestRetryPlayURLSource"], "network")
        XCTAssertEqual(emitted["apiScopeAcquiredBasis"],"combinedActorReturn")
        let initialScopeCacheCall = try XCTUnwrap(Double(try XCTUnwrap(emitted["apiScopeCacheCallMs"])))
        let initialCacheEnter = try XCTUnwrap(Double(try XCTUnwrap(emitted["apiCacheActorEnterMs"])))
        let initialCacheExit = try XCTUnwrap(Double(try XCTUnwrap(emitted["apiCacheActorExitMs"])))
        let initialScopeCacheReturn = try XCTUnwrap(Double(try XCTUnwrap(emitted["apiScopeCacheReturnedMs"])))
        XCTAssertLessThanOrEqual(initialScopeCacheCall,initialCacheEnter)
        XCTAssertLessThanOrEqual(initialCacheEnter,initialCacheExit)
        XCTAssertLessThanOrEqual(initialCacheExit,initialScopeCacheReturn)
        XCTAssertEqual(emitted["apiScopeAcquiredMs"],emitted["apiScopeCacheReturnedMs"])
        XCTAssertNotNil(Double(try XCTUnwrap(emitted["apiAdoptMs"])))
    }
}

extension Build1155iOSAPITraceTests {

    @MainActor
    func testConfirmedLinkRouterUsesOneAuthoritativeViewAndNeverStartsUnverifiedWBI() async throws {
        let session=makeMockSession()
        let (api,namespace)=try Self.makeIsolatedAPIClient(session:session)
        defer {
            session.invalidateAndCancel()
            UserDefaults(suiteName:namespace)?.removePersistentDomain(forName:namespace)
        }
        let bvid="BV1"+UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(9)
        let paths=OSAllocatedUnfairLock(initialState:[String]())
        StubPlayURLProtocol.handler={ request in
            let url=try XCTUnwrap(request.url)
            paths.withLock { $0.append(url.path) }
            guard url.path==BiliContentEndpoint.detailPath else{throw URLError(.badServerResponse)}
            let response=try XCTUnwrap(HTTPURLResponse(url:url,statusCode:200,httpVersion:"HTTP/1.1",headerFields:nil))
            let json:[String:Any]=["code":0,"data":["bvid":bvid,"aid":100111,"cid":11,"title":"fixture",
                "pages":[["cid":11,"page":1],["cid":22,"page":2]]]]
            return (response,try JSONSerialization.data(withJSONObject:json))
        }
        let plain=await AppLinkRouter.playbackDestination(for:.video(bvid:bvid,aid:nil,page:nil,cid:nil),sourceURL:nil,api:api)
        guard case .video=plain else{return XCTFail("ordinary BVID must defer to playback")}
        XCTAssertTrue(paths.withLock{$0.isEmpty})
        let exact=await AppLinkRouter.playbackDestination(for:.video(bvid:bvid,aid:nil,page:2,cid:22),sourceURL:nil,api:api)
        guard case .videoPart(let route)=exact else{return XCTFail("verified explicit part must navigate")}
        XCTAssertEqual(route.selectedCID,22)
        XCTAssertEqual(route.video.cid,22)
        XCTAssertEqual(route.video.bvid,bvid)
        XCTAssertEqual(paths.withLock{$0},[BiliContentEndpoint.detailPath])
        let conflict=await AppLinkRouter.playbackDestination(for:.video(bvid:bvid,aid:nil,page:1,cid:22),sourceURL:nil,api:api)
        guard case .playbackUnavailable=conflict else{return XCTFail("conflicting part must not play")}
        XCTAssertTrue(paths.withLock{$0.allSatisfy{$0==BiliContentEndpoint.detailPath}})
    }
}

extension Build1155iOSAPITraceTests {
    @MainActor func testConfirmedRouteExitAfterRetryClearsStablePlayerRetiresExactResumeReceipt() throws {
        let session = makeMockSession()
        let bvid = "BVResumeRouteExit",cid = 99881207
        let (vm,_,namespace) = try Self.makeIsolatedVideoDetailVM(session:session,bvid:bvid,pages:[(cid:cid,page:1)])
        defer {
            vm.stopAndClearStablePlayer()
            vm.clearStartupDiagnosticsLaunchBinding(clearLedgerSnapshot:true)
            session.invalidateAndCancel()
            UserDefaults(suiteName:namespace)?.removePersistentDomain(forName:namespace)
        }
        let ledger = StartupTapMeasurementLedger.shared
        let owner = vm.startupDiagnosticsOwnerID
        let tap = try XCTUnwrap(ledger.begin(bvid:bvid,cid:cid,source:"routeExitFixture",ownerID:owner))
        let claimed = try XCTUnwrap(ledger.claim(bvid:bvid,cid:cid,ownerID:owner))
        XCTAssertTrue(ledger.bind(claimed,bvid:bvid,cid:cid))
        vm.startupTapIntent = claimed
        vm.activeDiagnosticsTapID = claimed.id
        let old = try XCTUnwrap(ledger.beginResumeMeasurement(claimed,owner:owner,cid:cid,target:28))
        XCTAssertTrue(ledger.claimResumePreparation(old))
        vm.stablePlayerViewModel = PlayerStateViewModel(videoURL:URL(string:"https://example.com/route-exit.m4s"),
            audioURL:nil,title:"resume route fixture",referer:"https://www.bilibili.com",
            resumeTime:28,metricsID:bvid,engine:PlayerLifecycleEngineSpy(isPlaying:false),resumeMeasurement:old)
        ledger.recordAttemptFailure(claimed,bvid:bvid,cid:cid,attempt:old.attempt,reason:"watchdog:stallTimeout")
        // Real internal retry cleanup must NOT retire the logical open.
        vm.stopAndClearStablePlayer()
        XCTAssertNil(vm.stablePlayerViewModel)
        XCTAssertTrue(ledger.matches(claimed,bvid:bvid,cid:cid))

        // Another same-BVID/CID route's independent receipt must be protected.
        let foreignOwner = UUID()
        let foreignTap = try XCTUnwrap(ledger.begin(bvid:bvid,cid:cid,source:"differentRoute",ownerID:foreignOwner))
        let foreign = try XCTUnwrap(ledger.claim(bvid:bvid,cid:cid,ownerID:foreignOwner))
        defer { ledger.invalidate(foreign,reason:"fixtureCleanup") }
        XCTAssertTrue(ledger.bind(foreign,bvid:bvid,cid:cid))
        let foreignResume = try XCTUnwrap(ledger.beginResumeMeasurement(foreign,owner:foreignOwner,cid:cid,target:28))

        vm.isExitingVideoDetailRoute = true
        vm.stopPlaybackForNavigation()
        XCTAssertTrue(vm.isPlaybackInvalidatedForNavigation)
        XCTAssertFalse(ledger.matches(claimed,bvid:bvid,cid:cid))
        XCTAssertNil(ledger.beginResumeMeasurement(claimed,owner:owner,cid:cid,target:28))
        let ended = try XCTUnwrap(ledger.snapshot(ownerID:owner,tapID:tap.id,bvid:bvid,cid:cid))
        XCTAssertEqual(ended.invalidationReason,"navigation")
        XCTAssertTrue(ledger.active(foreign,attempt:foreignResume.attempt))
        XCTAssertEqual(foreign.id,foreignTap.id)
        vm.finishPlaybackStopAfterNavigationTransition()
    }
}
