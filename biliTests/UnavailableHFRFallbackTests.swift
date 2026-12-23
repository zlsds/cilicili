import Foundation
import XCTest

@testable import bili

final class UnavailableHFRFallbackTests: XCTestCase {
    private static let defaultVideoURL = "https://upos.example.com/video.m4s?deadline=4102444800"
    private static let defaultAudioURL = "https://upos.example.com/audio.m4s?deadline=4102444800"

    override func tearDown() {
        HFRFallbackTestURLProtocol.reset()
        super.tearDown()
    }

    func testQ120AbsentAcceptsPlayableAdvertisedQ116AcrossSub50AndUnknownFPS() throws {
        let frameRates: [String?] = ["40.289", "45", "47.6", "48000/1001", "30", nil]
        for frameRate in frameRates {
            let data = try makeDASHData(
                quality: 116,
                declaredQualities: [116, 80],
                frameRate: frameRate)
            XCTAssertTrue(
                BiliAPIClient.canUseUnavailablePreferredStartupFallback(
                    data, requestedQuality: 120, isAuthoritativeSource: true),
                "Expected q120 absent -> q116 fps=\(frameRate ?? "nil") to be accepted as verified fallback")
            XCTAssertTrue(
                BiliAPIClient.canUsePiliPlusCompatibilityResponse(data, requestedQuality: 120),
                "Expected PiliPlus compatibility to accept q116 fps=\(frameRate ?? "nil") when q120 absent")
            XCTAssertEqual(BiliAPIClient.startupCandidateQuality(in: data, requestedQuality: 120), 116)

            // Explicit target q116 MUST remain strictly >= 50 fps.
            XCTAssertFalse(
                data.hasPlayableMediaQuality(116),
                "q116 fps=\(frameRate ?? "nil") must not satisfy exact q116 HFR requirement")
            XCTAssertFalse(
                BiliAPIClient.canUsePiliPlusCompatibilityResponse(data, requestedQuality: 116),
                "Exact q116 request must stay strict for fps=\(frameRate ?? "nil")")
            XCTAssertFalse(
                BiliAPIClient.canUseUnavailablePreferredStartupFallback(
                    data, requestedQuality: 116, isAuthoritativeSource: true),
                "Exact q116 advertised request must not accept sub-50fps q116")
        }
    }

    func testQ80AbsentAcceptsPlayableAdvertisedQ74AcrossSub50AndUnknownFPS() throws {
        let frameRates: [String?] = ["40.289", "45", "47.6", "48000/1001", "30", nil]
        for frameRate in frameRates {
            let data = try makeDASHData(
                quality: 74,
                declaredQualities: [74, 64],
                frameRate: frameRate)
            for target in [80, 112, 120] {
                XCTAssertTrue(
                    BiliAPIClient.canUseUnavailablePreferredStartupFallback(
                        data, requestedQuality: target, isAuthoritativeSource: true),
                    "Expected target=\(target) absent -> q74 fps=\(frameRate ?? "nil") accepted")
                XCTAssertTrue(
                    BiliAPIClient.canUsePiliPlusCompatibilityResponse(data, requestedQuality: target),
                    "Expected PiliPlus compatibility to accept q74 fps=\(frameRate ?? "nil") for target=\(target)")
                XCTAssertEqual(BiliAPIClient.startupCandidateQuality(in: data, requestedQuality: target), 74)
            }

            // Explicit target q74 MUST remain strictly >= 50 fps.
            XCTAssertFalse(
                data.hasPlayableMediaQuality(74),
                "q74 fps=\(frameRate ?? "nil") must not satisfy exact q74 HFR requirement")
            XCTAssertFalse(
                BiliAPIClient.canUsePiliPlusCompatibilityResponse(data, requestedQuality: 74),
                "Exact q74 request must stay strict for fps=\(frameRate ?? "nil")")
        }
    }

    func testRejectsNonAuthoritativeAdvertisedUnknownAndMissingHighestRung() throws {
        let q116 = try makeDASHData(quality: 116, declaredQualities: [116, 80], frameRate: "40.289")
        XCTAssertFalse(
            BiliAPIClient.canUseUnavailablePreferredStartupFallback(
                q116, requestedQuality: 120, isAuthoritativeSource: false))

        let targetAdvertised = try makeDASHData(quality: 116, declaredQualities: [120, 116], frameRate: "40.289")
        XCTAssertFalse(
            BiliAPIClient.canUseUnavailablePreferredStartupFallback(
                targetAdvertised, requestedQuality: 120, isAuthoritativeSource: true))
        XCTAssertFalse(BiliAPIClient.canUsePiliPlusCompatibilityResponse(targetAdvertised, requestedQuality: 120))

        let metadataAbsent = try makeDASHData(quality: 116, declaredQualities: nil, frameRate: "40.289")
        XCTAssertFalse(
            BiliAPIClient.canUseUnavailablePreferredStartupFallback(
                metadataAbsent, requestedQuality: 120, isAuthoritativeSource: true))
        XCTAssertFalse(BiliAPIClient.canUsePiliPlusCompatibilityResponse(metadataAbsent, requestedQuality: 120))

        let highestRungMissing = try makeDASHData(quality: 74, declaredQualities: [116, 74], frameRate: "40.289")
        XCTAssertFalse(
            BiliAPIClient.canUseUnavailablePreferredStartupFallback(
                highestRungMissing, requestedQuality: 120, isAuthoritativeSource: true))
        XCTAssertFalse(BiliAPIClient.canUsePiliPlusCompatibilityResponse(highestRungMissing, requestedQuality: 120))
    }

    func testRejectsUnplayableRelativeEmptyLocalMissingAudioProgressiveAndIncompatibleStreams() throws {
        // Missing video URL
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(quality: 116, declaredQualities: [116], frameRate: "40.289", videoURL: nil),
                requestedQuality: 120))
        // Empty video URL
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(quality: 116, declaredQualities: [116], frameRate: "40.289", videoURL: ""),
                requestedQuality: 120))
        // Missing audio stream
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(quality: 116, declaredQualities: [116], frameRate: "40.289", includesAudio: false),
                requestedQuality: 120))
        // Empty audio URL
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(quality: 116, declaredQualities: [116], frameRate: "40.289", audioURL: ""),
                requestedQuality: 120))
        // Relative video URL
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(quality: 116, declaredQualities: [116], frameRate: "40.289", videoURL: "video.m4s"),
                requestedQuality: 120))
        // Relative audio URL
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(quality: 116, declaredQualities: [116], frameRate: "40.289", audioURL: "/audio.m4s"),
                requestedQuality: 120))
        // Local file:// URL
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(
                    quality: 116, declaredQualities: [116], frameRate: "40.289", audioURL: "file:///tmp/audio.m4s"),
                requestedQuality: 120))
        // Hostless https:/// URL
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(
                    quality: 116, declaredQualities: [116], frameRate: "40.289", videoURL: "https:///video.m4s"),
                requestedQuality: 120))
        // Empty-host http:// URL
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(quality: 116, declaredQualities: [116], frameRate: "40.289", audioURL: "http://"),
                requestedQuality: 120))
        // Progressive durl-only (no videoStream/audioStream)
        let progressiveJSON = """
            {
              "quality": 116,
              "accept_quality": [116, 80],
              "durl": [{"url": "https://upos.example.com/progressive-116.mp4"}]
            }
            """
        let progressive = try JSONDecoder().decode(PlayURLData.self, from: Data(progressiveJSON.utf8))
        XCTAssertFalse(
            BiliAPIClient.canUseUnavailablePreferredStartupFallback(
                progressive, requestedQuality: 120, isAuthoritativeSource: true))

        // Hardware-incompatible video codec (vp09)
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(
                    quality: 116, declaredQualities: [116], frameRate: "40.289", videoCodec: "vp09.00.10.08",
                    videoCodecID: 99),
                requestedQuality: 120))
        // Hardware-incompatible audio codec (vorbis)
        XCTAssertFalse(
            BiliAPIClient.canUsePiliPlusCompatibilityResponse(
                try makeDASHData(
                    quality: 116, declaredQualities: [116], frameRate: "40.289", audioCodec: "vorbis"),
                requestedQuality: 120))

        #if targetEnvironment(simulator)
            // Dynamic range compatibility gate stays enforced (simulator rejects HDR/Dolby).
            let dolbyVisionVariant = PlayVariant(
                quality: 116,
                title: "1080P 杜比视界",
                videoURL: URL(string: Self.defaultVideoURL),
                audioURL: URL(string: Self.defaultAudioURL),
                videoStream: DASHStream(
                    id: 116, url: URL(string: Self.defaultVideoURL)!, backupURLs: [], bandwidth: 1_000_000,
                    codecs: "hvc1.1.6.L120.90", codecid: 12, width: 1920, height: 864,
                    frameRate: "40.289", mimeType: "video/mp4", segmentBase: nil),
                audioStream: DASHStream(
                    id: 30280, url: URL(string: Self.defaultAudioURL)!, backupURLs: [], bandwidth: 128_000,
                    codecs: "mp4a.40.2", codecid: nil, width: nil, height: nil,
                    frameRate: nil, mimeType: "audio/mp4", segmentBase: nil),
                codec: "HEVC",
                resolution: "1920x864",
                frameRate: "40.289",
                bandwidth: 1_000_000,
                isHDR: true,
                badge: nil)
            XCTAssertFalse(dolbyVisionVariant.isHardwareDecodingCompatible)
        #endif
    }

    func testNormal60FPSAndTargetSatisfiedAndManualQualitySwitch() throws {
        let q116_60 = try makeDASHData(quality: 116, declaredQualities: [116, 80], frameRate: "60000/1001")
        XCTAssertTrue(q116_60.hasPlayableMediaQuality(116))
        XCTAssertTrue(BiliAPIClient.canUsePiliPlusCompatibilityResponse(q116_60, requestedQuality: 116))
        XCTAssertEqual(BiliAPIClient.startupCandidateQuality(in: q116_60, requestedQuality: 116), 116)

        let q120 = try makeDASHData(quality: 120, declaredQualities: [120, 116, 80], frameRate: "30")
        XCTAssertTrue(q120.hasPlayableMediaQuality(120))
        XCTAssertTrue(BiliAPIClient.canUsePiliPlusCompatibilityResponse(q120, requestedQuality: 120))

        // Manual switch to q80 when q116@40.289 and q80@30 are both returned
        let switchJSON = """
            {
              "quality": 80,
              "accept_quality": [116, 80, 64],
              "dash": {
                "video": [
                  {
                    "id": 116,
                    "base_url": "\(Self.defaultVideoURL)",
                    "codecs": "hvc1.1.6.L120.90",
                    "codecid": 12,
                    "width": 1920,
                    "height": 864,
                    "frame_rate": "40.289"
                  },
                  {
                    "id": 80,
                    "base_url": "https://upos.example.com/video-80.m4s?deadline=4102444800",
                    "codecs": "hvc1.1.6.L120.90",
                    "codecid": 12,
                    "width": 1920,
                    "height": 864,
                    "frame_rate": "30"
                  }
                ],
                "audio": [
                  {
                    "id": 30280,
                    "base_url": "\(Self.defaultAudioURL)",
                    "codecs": "mp4a.40.2"
                  }
                ]
              }
            }
            """
        let switchData = try JSONDecoder().decode(PlayURLData.self, from: Data(switchJSON.utf8))
        XCTAssertTrue(switchData.hasPlayableMediaQuality(80))
        XCTAssertEqual(BiliAPIClient.startupCandidateQuality(in: switchData, requestedQuality: 80), 80)
        XCTAssertTrue(BiliAPIClient.canUsePiliPlusCompatibilityResponse(switchData, requestedQuality: 80))
    }

    func testCodecFallbackChecksFamilyAndPreservesStrictExactHFR() throws {
        let defaults = UserDefaults.standard
        let previousCodec = defaults.object(forKey: VideoCodecPreference.storageKey)
        defaults.set(VideoCodecPreference.preferHEVC.rawValue, forKey: VideoCodecPreference.storageKey)
        defer {
            if let previousCodec {
                defaults.set(previousCodec, forKey: VideoCodecPreference.storageKey)
            } else {
                defaults.removeObject(forKey: VideoCodecPreference.storageKey)
            }
        }

        let q116HEVC = try makeDASHData(
            quality: 116, declaredQualities: [116, 80], frameRate: "40.289",
            videoCodec: "hvc1.1.6.L120.90", videoCodecID: 12)
        XCTAssertFalse(
            BiliAPIClient.shouldContinueCodecFallback(
                for: q116HEVC, requestedQuality: 120, requestedCodecFamily: .hevc,
                allowsUnavailableQualityFallback: true))
        XCTAssertTrue(
            BiliAPIClient.shouldContinueCodecFallback(
                for: q116HEVC, requestedQuality: 120, requestedCodecFamily: .av1,
                allowsUnavailableQualityFallback: true))
        XCTAssertTrue(
            BiliAPIClient.shouldContinueCodecFallback(
                for: q116HEVC, requestedQuality: 120, requestedCodecFamily: .h264,
                allowsUnavailableQualityFallback: true))
        XCTAssertTrue(
            BiliAPIClient.shouldContinueCodecFallback(
                for: q116HEVC, requestedQuality: 120, requestedCodecFamily: .hevc,
                allowsUnavailableQualityFallback: false))
        XCTAssertTrue(
            BiliAPIClient.shouldContinueCodecFallback(
                for: q116HEVC, requestedQuality: 116, requestedCodecFamily: .hevc,
                allowsUnavailableQualityFallback: true))

        let q74HEVC = try makeDASHData(
            quality: 74, declaredQualities: [74, 64], frameRate: "40.289",
            videoCodec: "hvc1.1.6.L120.90", videoCodecID: 12)
        XCTAssertFalse(
            BiliAPIClient.shouldContinueCodecFallback(
                for: q74HEVC, requestedQuality: 80, requestedCodecFamily: .hevc,
                allowsUnavailableQualityFallback: true))
        XCTAssertTrue(
            BiliAPIClient.shouldContinueCodecFallback(
                for: q74HEVC, requestedQuality: 80, requestedCodecFamily: .av1,
                allowsUnavailableQualityFallback: true))
        XCTAssertTrue(
            BiliAPIClient.shouldContinueCodecFallback(
                for: q74HEVC, requestedQuality: 74, requestedCodecFamily: .hevc,
                allowsUnavailableQualityFallback: true))
    }

    @MainActor func testStartupPlayURLClosesOnFirstRequestAndHitsScopedAPICacheOnSecondOpen() async throws {
        let defaults = UserDefaults.standard
        let previousCodec = defaults.object(forKey: VideoCodecPreference.storageKey)
        defaults.set(VideoCodecPreference.preferHEVC.rawValue, forKey: VideoCodecPreference.storageKey)
        defer {
            if let previousCodec {
                defaults.set(previousCodec, forKey: VideoCodecPreference.storageKey)
            } else {
                defaults.removeObject(forKey: VideoCodecPreference.storageKey)
            }
        }

        let bvid = "BV1hfrFallback\(UUID().uuidString.prefix(8))"
        let cid = 90_116
        let playURLJSON = """
            {
              "code": 0,
              "data": {
                "quality": 116,
                "accept_quality": [116, 80, 64],
                "support_formats": [
                  {"quality": 116, "format": "flv_p60", "new_description": "1080P 60帧"},
                  {"quality": 80, "format": "flv", "new_description": "1080P 高清"},
                  {"quality": 64, "format": "flv720", "new_description": "720P 高清"}
                ],
                "dash": {
                  "video": [
                    {
                      "id": 116,
                      "base_url": "\(Self.defaultVideoURL)",
                      "codecs": "hvc1.1.6.L120.90",
                      "codecid": 12,
                      "width": 1920,
                      "height": 864,
                      "frame_rate": "40.289",
                      "mime_type": "video/mp4"
                    }
                  ],
                  "audio": [
                    {
                      "id": 30280,
                      "base_url": "\(Self.defaultAudioURL)",
                      "codecs": "mp4a.40.2",
                      "mime_type": "audio/mp4"
                    }
                  ]
                }
              }
            }
            """
        let playURLRequests = HFRFallbackCounter()
        let webpageRequests = HFRFallbackCounter()

        HFRFallbackTestURLProtocol.install { request in
            if request.url?.path == "/x/web-interface/nav" {
                let body = #"{"code":0,"data":{"wbi_img":{"img_url":"https://i.example.com/abc.png","sub_url":"https://i.example.com/def.png"}}}"#
                return Self.httpResponse(for: request, body: body)
            }
            if request.url?.path == "/x/player/wbi/playurl" {
                playURLRequests.increment()
                return Self.httpResponse(for: request, body: playURLJSON)
            }
            return Self.httpResponse(for: request, body: #"{"code":-404,"message":"unexpected"}"#)
        }

        let sharedCache = PlayURLCache()
        let api = try makeTestAPI(
            cookieHeader: "SESSDATA=session-value; DedeUserID=1001",
            playURLCache: sharedCache,
            webPagePlayInfoStreamFetch: { _, _ in
                webpageRequests.increment()
                throw URLError(.cancelled)
            })

        // First open / preload closes on the first WBI playurl response (no rescue, no hedge, no fullFallback).
        let first = try await api.fetchStartupPlayURL(
            bvid: bvid, cid: cid, preferredQuality: 120, requestSource: .preload)
        XCTAssertEqual(first.quality, 116)
        XCTAssertEqual(playURLRequests.value, 1, "Expected exactly 1 WBI playurl request on q120->q116@40.289")
        XCTAssertEqual(webpageRequests.value, 0, "Webpage hedge must not trigger when base closes immediately")

        // Second open with the same target & login scope hits scoped API L2 cache (request count stays 1).
        let second = try await api.fetchStartupPlayURL(
            bvid: bvid, cid: cid, preferredQuality: 120, requestSource: .foreground)
        XCTAssertEqual(second.quality, 116)
        XCTAssertEqual(playURLRequests.value, 1, "Second open for same target & scope must hit scoped API cache")

        // Different account scope MUST NOT hit the cached entry from MID=1001.
        let otherAccountAPI = try makeTestAPI(
            cookieHeader: "SESSDATA=other-session; DedeUserID=2002",
            playURLCache: sharedCache,
            webPagePlayInfoStreamFetch: { _, _ in
                webpageRequests.increment()
                throw URLError(.cancelled)
            })
        let third = try await otherAccountAPI.fetchStartupPlayURL(
            bvid: bvid, cid: cid, preferredQuality: 120, requestSource: .foreground)
        XCTAssertEqual(third.quality, 116)
        XCTAssertEqual(playURLRequests.value, 2, "Different login scope must miss scoped API cache")
    }

    // MARK: - Helpers

    private func makeDASHData(
        quality: Int,
        declaredQualities: [Int]?,
        frameRate: String?,
        videoURL: String? = defaultVideoURL,
        audioURL: String? = defaultAudioURL,
        includesAudio: Bool = true,
        videoCodec: String = "hvc1.1.6.L120.90",
        videoCodecID: Int = 12,
        audioCodec: String = "mp4a.40.2"
    ) throws -> PlayURLData {
        var video: [String: Any] = [
            "id": quality,
            "bandwidth": 1_200_000,
            "codecs": videoCodec,
            "codecid": videoCodecID,
            "width": 1920,
            "height": 864,
            "mime_type": "video/mp4",
        ]
        if let videoURL { video["base_url"] = videoURL }
        if let frameRate { video["frame_rate"] = frameRate }
        var dash: [String: Any] = ["duration": 120, "video": [video]]
        if includesAudio {
            var audio: [String: Any] = [
                "id": 30280,
                "bandwidth": 128_000,
                "codecs": audioCodec,
                "mime_type": "audio/mp4",
            ]
            if let audioURL { audio["base_url"] = audioURL }
            dash["audio"] = [audio]
        }
        var payload: [String: Any] = ["quality": quality, "dash": dash]
        if let declaredQualities { payload["accept_quality"] = declaredQualities }
        let raw = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(PlayURLData.self, from: raw)
    }

    @MainActor private func makeTestAPI(
        cookieHeader: String,
        playURLCache: PlayURLCache,
        webPagePlayInfoStreamFetch:
            @escaping @Sendable (URLRequest, Float) async throws -> BiliWebPagePlayInfoStreamResult
    ) throws -> BiliAPIClient {
        let service = "UnavailableHFRFallbackTests.\(UUID().uuidString)"
        let keychain = KeychainStore.inMemory(service: service)
        let cookieValues = cookieHeader.split(separator: ";").reduce(into: [String: String]()) { values, item in
            let parts = item.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return }
            values[String(parts[0]).trimmingCharacters(in: .whitespaces)] = String(parts[1]).trimmingCharacters(
                in: .whitespaces)
        }
        try keychain.save(cookieHeader, for: "LOGIN_COOKIE_HEADER")
        try keychain.save(cookieValues["SESSDATA"] ?? "", for: "SESSDATA")
        try keychain.save(LoginCredentialKind.web.rawValue, for: "LOGIN_CREDENTIAL_KIND")
        let sessionStore = SessionStore(keychain: keychain)
        if cookieValues["DedeUserID"] != nil {
            try sessionStore.saveLoginCookies(cookieValues, credentialKind: .web)
        }
        let libraryStore = LibraryStore(userDefaults: UserDefaults(suiteName: service)!)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HFRFallbackTestURLProtocol.self]
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        return BiliAPIClient(
            session: session,
            sessionStore: sessionStore,
            libraryStore: libraryStore,
            homeRecommendDiagnosticsStore: .shared,
            playURLCache: playURLCache,
            webPagePlayInfoStreamFetch: webPagePlayInfoStreamFetch)
    }

    private nonisolated static func httpResponse(for request: URLRequest, body: String) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        return (response, Data(body.utf8))
    }
}

private final class HFRFallbackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0
    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class HFRFallbackTestURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler?

    static func install(_ handler: @escaping Handler) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let activeHandler = Self.handler
        Self.lock.unlock()
        guard let activeHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try activeHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
