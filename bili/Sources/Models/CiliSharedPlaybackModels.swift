import Foundation
import CoreGraphics
import VideoToolbox

nonisolated extension String {
    var emptyToNil: String? { isEmpty ? nil : self }
    @inline(__always) internal static func isWhitespaceOrNewlineScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v < 0x80 { return v == 0x20 || (v >= 0x09 && v <= 0x0D) }
        switch v {
        case 0x0085, 0x00A0, 0x1680, 0x2000...0x200B, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }
    var trimmedNil: String? {
        guard !isEmpty else { return nil }
        let utf8View = self.utf8
        let firstByte = utf8View[utf8View.startIndex]
        let lastByte = utf8View[utf8View.index(before: utf8View.endIndex)]
        if firstByte >= 0x21 && firstByte <= 0x7E && lastByte >= 0x21 && lastByte <= 0x7E {
            return self
        }
        let scalars = self.unicodeScalars
        var start = scalars.startIndex
        var end = scalars.endIndex
        while start < end, Self.isWhitespaceOrNewlineScalar(scalars[start]) {
            start = scalars.index(after: start)
        }
        guard start < end else { return nil }
        while end > start {
            let prev = scalars.index(before: end)
            if Self.isWhitespaceOrNewlineScalar(scalars[prev]) {
                end = prev
            } else {
                break
            }
        }
        if start == scalars.startIndex && end == scalars.endIndex { return self }
        return String(scalars[start..<end])
    }
}
extension KeyedDecodingContainer {
    nonisolated func req<T: Decodable>(_ key: Key) throws -> T { try decode(T.self, forKey: key) }
    nonisolated func opt<T: Decodable>(_ key: Key) throws -> T? { try decodeIfPresent(T.self, forKey: key) }
    nonisolated func firstOpt<T: Decodable>(_ keys: Key...) throws -> T? {
        for key in keys { if let value = try decodeIfPresent(T.self, forKey: key) { return value } }
        return nil
    }
    nonisolated func soft<T: Decodable>(_ keys: Key...) -> T? {
        for key in keys { if let value = try? decodeIfPresent(T.self, forKey: key) { return value } }
        return nil
    }
    nonisolated func lossyInt(_ keys: Key...) -> Int? {
        for key in keys { if let value = decodeLossyIntIfPresent(forKey: key) { return value } }
        return nil
    }
    nonisolated func lossyDouble(_ keys: Key...) -> Double? {
        for key in keys {
            if let v = try? decodeIfPresent(Double.self, forKey: key) { return v }
            if let v = try? decodeIfPresent(Int.self, forKey: key) { return Double(v) }
            if let v = (try? decodeIfPresent(String.self, forKey: key)).flatMap(Double.init) { return v }
        }
        return nil
    }
    nonisolated func lossyStr(_ keys: Key...) -> String? {
        for key in keys {
            if let v = try? decodeIfPresent(String.self, forKey: key) { return v }
            if let v = try? decodeIfPresent(Int.self, forKey: key) { return String(v) }
            if let v = try? decodeIfPresent(Double.self, forKey: key) {
                return BiliSharedFormatting.fixedDecimal(v, fractionDigits: 3)
            }
        }
        return nil
    }
    nonisolated func lossyBool(_ keys: Key...) -> Bool? {
        for key in keys {
            if let v = try? decodeIfPresent(Bool.self, forKey: key) { return v }
            if let v = try? decodeIfPresent(Int.self, forKey: key) { return v != 0 }
            switch (try? decodeIfPresent(String.self, forKey: key))?.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: continue
            }
        }
        return nil
    }
    nonisolated func anyTruthy(_ keys: Key...) -> Bool {
        for key in keys {
            guard contains(key) else { continue }
            if let flag = try? decodeIfPresent(Bool.self, forKey: key) {
                if flag { return true }
                continue
            }
            if (decodeLossyIntIfPresent(forKey: key) ?? 0) > 0 { return true }
            if ["true", "1", "yes"].contains(
                (try? decodeIfPresent(String.self, forKey: key))?.trimmedNil?.lowercased() ?? ""
            ) {
                return true
            }
        }
        return false
    }
    nonisolated func decodeLossyIntIfPresent(forKey key: Key) -> Int? {
        if let v = try? decodeIfPresent(Int.self, forKey: key) { return v }
        if let v = try? decodeIfPresent(Double.self, forKey: key) { return Int(exactly: v.rounded(.towardZero)) }
        return (try? decodeIfPresent(String.self, forKey: key)).flatMap(Int.init)
    }
}

nonisolated enum BiliSharedFormatting {
    static func fixedDecimal(_ value: Double, fractionDigits: Int) -> String {
        guard value.isFinite else {
            return String(format: "%.\(max(fractionDigits, 0))f", value)
        }
        let scale: Double
        let divisor: Int64
        switch fractionDigits {
        case 1:
            scale = 10
            divisor = 10
        case 2:
            scale = 100
            divisor = 100
        case 3:
            scale = 1_000
            divisor = 1_000
        default:
            return String(format: "%.\(max(fractionDigits, 0))f", value)
        }
        let absScaled = (abs(value) * scale).rounded()
        guard absScaled < Double(Int64.max / 2) else {
            return String(format: "%.\(fractionDigits)f", value)
        }
        let total = Int64(absScaled)
        let integerPart = total / divisor
        let fractionPart = total % divisor
        let signPrefix = value.sign == .minus ? "-" : ""
        switch fractionDigits {
        case 1:
            return "\(signPrefix)\(integerPart).\(fractionPart)"
        case 2:
            let frac = fractionPart < 10 ? "0\(fractionPart)" : "\(fractionPart)"
            return "\(signPrefix)\(integerPart).\(frac)"
        default:
            let frac: String =
                if fractionPart < 10 {
                    "00\(fractionPart)"
                } else if fractionPart < 100 {
                    "0\(fractionPart)"
                } else {
                    "\(fractionPart)"
                }
            return "\(signPrefix)\(integerPart).\(frac)"
        }
    }
}
nonisolated enum AV1HardwareDecodeProbeResult: Equatable, Sendable {
    case supported, unsupported, simulator
    var isSupported: Bool { self == .supported }
    var settingsStatusTitle: String {
        switch self {
        case .supported: "可用"
        case .unsupported: "不支持"
        case .simulator: "模拟器"
        }
    }
    var detail: String {
        switch self {
        case .supported: "系统已确认此设备支持 AV1 硬解。首选编码中可以选择“优先 AV1”，没有 AV1 视频流时会自动降级。"
        case .unsupported: "系统未报告 AV1 硬解能力。为避免软件解码造成耗电、发热或卡顿，应用不会提供 AV1 播放选项。"
        case .simulator: "iOS 模拟器不提供可用的 AV1 硬解能力。请在真机上检测。"
        }
    }
}

nonisolated enum PlaybackCodecPolicy {
    nonisolated static var av1HardwareDecodeProbe: AV1HardwareDecodeProbeResult {
        #if targetEnvironment(simulator)
            .simulator
        #else
            VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) ? .supported : .unsupported
        #endif
    }
    nonisolated static var canDecodeAV1: Bool { av1HardwareDecodeProbe.isSupported }
    nonisolated static var canDecodeHEVC: Bool {
        #if targetEnvironment(simulator)
            true
        #else
            VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        #endif
    }
    nonisolated static var canDecodeHDRVideo: Bool {
        #if targetEnvironment(simulator)
            false
        #else
            canDecodeHEVC
        #endif
    }
    nonisolated static func canDecode(dynamicRange: BiliVideoDynamicRange) -> Bool {
        dynamicRange == .sdr ? true : canDecodeHDRVideo
    }
    nonisolated static func unsupportedDynamicRangeReason(for dynamicRange: BiliVideoDynamicRange) -> String? {
        guard !canDecode(dynamicRange: dynamicRange) else { return nil }
        #if targetEnvironment(simulator)
            return "模拟器暂不支持 HDR/Dolby"
        #else
            return "当前设备暂不可播"
        #endif
    }
    nonisolated static var requiresHEVCPlayback: Bool { true }
    nonisolated static var allowsNonHEVCHardwareFallback: Bool { true }
    nonisolated static var requiresAACAudioPlayback: Bool { true }
}

nonisolated struct StartupCIDBoundIdentity:Equatable,Sendable {
    let bvid:String
    let cid:Int
    func matches(bvid:String,cid:Int)->Bool{self.bvid==bvid && self.cid==cid}
}
nonisolated struct VerifiedStartupFallbackProof: Sendable {
    let bvid: String
    let cid: Int
    let page: Int?
    let requestedQuality, selectedQuality: Int
    let networkGeneration: UInt64
    let cachePlatform: String
    let requiresHardwareDecode, prefersBackupAudioURL: Bool
    let verifiedVideoStream, verifiedAudioStream: DASHStream
    let isCIDBound:Bool
    let excludeBiliMCDN: Bool

    nonisolated init(
        bvid: String,
        cid: Int,
        page: Int?,
        requestedQuality: Int,
        selectedQuality: Int,
        networkGeneration: UInt64,
        cachePlatform: String,
        requiresHardwareDecode: Bool,
        prefersBackupAudioURL: Bool,
        verifiedVideoStream: DASHStream,
        verifiedAudioStream: DASHStream,
        isCIDBound: Bool,
        excludeBiliMCDN: Bool = SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
    ) {
        self.bvid = bvid
        self.cid = cid
        self.page = page
        self.requestedQuality = requestedQuality
        self.selectedQuality = selectedQuality
        self.networkGeneration = networkGeneration
        self.cachePlatform = cachePlatform
        self.requiresHardwareDecode = requiresHardwareDecode
        self.prefersBackupAudioURL = prefersBackupAudioURL
        self.verifiedVideoStream = verifiedVideoStream
        self.verifiedAudioStream = verifiedAudioStream
        self.isCIDBound = isCIDBound
        self.excludeBiliMCDN = excludeBiliMCDN
    }

    func matches(bvid: String, cid: Int, page: Int?, requestedQuality: Int,
        networkGeneration: UInt64) -> Bool {
        self.bvid == bvid && self.cid == cid && (self.page ?? 1) == (page ?? 1)
            && self.requestedQuality == requestedQuality && selectedQuality < requestedQuality
            && self.networkGeneration == networkGeneration
    }
    /// Cache consumption requires a proof created only by an authoritative race,
    /// not inferred from a lower-quality payload or an expiry/deadline result.
    func permitsCachedFallback(data: PlayURLData, bvid: String, cid: Int, page: Int?,
        requestedQuality: Int, networkGeneration: UInt64, cachePlatform: String,
        requiresHardwareDecode: Bool, prefersBackupAudioURL: Bool, selected: PlayVariant,
        projection: PlayURLData.CanonicalVariantProjection? = nil,
        excludeBiliMCDN: Bool? = nil) -> Bool {
        let effectiveExcludeBiliMCDN = excludeBiliMCDN
            ?? projection?.policy.excludeBiliMCDN
            ?? SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
        let canUseFallback = projection?.canUseUnavailablePreferredStartupFallback(
            requestedQuality: requestedQuality, isAuthoritativeSource: true)
            ?? SharedPlayURLCodecPolicy.canUseUnavailablePreferredStartupFallback(data,
                requestedQuality: requestedQuality, isAuthoritativeSource: true)
        return matches(bvid: bvid, cid: cid, page: page, requestedQuality: requestedQuality,
            networkGeneration: networkGeneration)
            && self.cachePlatform == cachePlatform
            && self.requiresHardwareDecode == requiresHardwareDecode
            && self.prefersBackupAudioURL == prefersBackupAudioURL
            && self.excludeBiliMCDN == effectiveExcludeBiliMCDN
            && (projection?.hasExplicitlyUnavailableQuality(requestedQuality) ?? data.hasExplicitlyUnavailableQuality(requestedQuality))
            && canUseFallback
            && matchesRepresentation(selected)
    }
    func matchesRepresentation(_ variant: PlayVariant) -> Bool {
        variant.isPlayable && !variant.isProgressiveFastStart && variant.quality == selectedQuality
            && variant.videoStream == verifiedVideoStream && variant.audioStream == verifiedAudioStream
    }
}
nonisolated struct PlayURLData: Decodable, Sendable {
    let code: Int?
    let message: String?
    let durl: [PlayDURL]?
    let dash: DASHInfo?
    let quality: Int?
    let acceptQuality: [Int]?
    let acceptDescription: [String]?
    let supportFormats: [PlaySupportFormat]?
    let lastPlayTime: TimeInterval?
    let lastPlayCID: Int?
    // Only the authoritative startup selection path can provide this in-process proof.
    // Normal decoding and merging stream responses deliberately leave it nil.
    var verifiedStartupFallback: VerifiedStartupFallbackProof? = nil
    var startupCIDBoundIdentity:StartupCIDBoundIdentity?=nil
    // In-process proof from the actual authenticated request; never decoded
    // from JSON or synthesized by a fallback transaction.
    var audioRecoveryLaneOrigin:MPVExhaustedAudioLaneRecovery.ResponseOrigin?=nil
    enum CodingKeys: String, CodingKey {
        case code, message, durl, dash, quality, acceptQuality = "accept_quality"
        case acceptDescription = "accept_description", supportFormats = "support_formats"
        case lastPlayTime = "last_play_time", lastPlayCID = "last_play_cid"
    }
}
nonisolated struct PlaySupportFormat: Decodable, Sendable {
    let quality: Int?
    let format, newDescription, displayDescription, legacyDescription, superscript: String?
    let codecs: [String]?
    enum CodingKeys: String, CodingKey {
        case quality, format, superscript, codecs, newDescription = "new_description"
        case displayDescription = "display_desc", legacyDescription = "description"
    }
    nonisolated var title: String? { [newDescription, legacyDescription,
        displayDescription].compactMap { $0?.emptyToNil }.first }
    nonisolated var badge: String? { superscript?.emptyToNil }
    nonisolated var codecLabel: String? {
        guard let codecs, !codecs.isEmpty else { return nil }
        var labels = [String]()
        for codec in codecs {
            if let label = DASHStream.codecLabel(for: codec), !labels.contains(label) { labels.append(label) }
        }
        return labels.isEmpty ? nil : labels.joined(separator: "/")
    }
}

nonisolated struct PlayDURL: Decodable, Sendable {
    let url: String
    let backupURL: [String]?
    enum CodingKeys: String, CodingKey { case url, backupURL = "backup_url" }
}
nonisolated struct DASHInfo: Sendable {
    let duration: Int?
    let video, audio: [DASHStream]?
    nonisolated var rankedAudioStreams: [DASHStream] {
        (audio ?? []).filter(\.isHardwareDecodingCompatibleAudio).sorted {
            $0.audioPlaybackRank != $1.audioPlaybackRank
                ? $0.audioPlaybackRank < $1.audioPlaybackRank : ($0.bandwidth ?? 0) > ($1.bandwidth ?? 0)
        }
    }
    /// Preserve audio codec/bitrate order, testing only the caller’s existing CDN URL
    /// resolver. This is syntactic eligibility, not a network probe or decoded-audio claim.
    nonisolated static func firstRoutableAudio(
        in ranked: [DASHStream], fallbackAllowed: (URL) -> Bool = { _ in true },
        resolveURL: (DASHStream) -> URL?
    ) -> (stream: DASHStream, url: URL)? {
        for (index, stream) in ranked.enumerated() {
            guard let url = resolveURL(stream), url.scheme?.lowercased() == "https",
                BiliDeclaredMediaPolicy.isUsableDeclaredURL(url) else { continue }
            // The original first-choice route keeps its existing policy. A *new* lower-track
            // promotion may use only its own declared address, never manufacture a host or
            // silently bypass an explicitly selected manual CDN.
            if index > 0 {
                let declared = BiliDeclaredMediaPolicy.candidates(
                    primary: URL(string: stream.baseURL), backups: stream.backupPlayURLs)
                guard declared.contains(url), fallbackAllowed(url) else { continue }
            }
            return (stream, url)
        }
        return nil
    }
    nonisolated var bestAudioStream: DASHStream? {
        Self.firstRoutableAudio(in: rankedAudioStreams) { $0.playURL(cdnPreference: .automatic) }?.stream
    }
    nonisolated func mergingStreams(from other: DASHInfo?) -> DASHInfo {
        DASHInfo(
            duration: duration ?? other?.duration, video: Self.mergedStreams(primary: video, secondary: other?.video),
            audio: Self.mergedStreams(primary: audio, secondary: other?.audio))
    }
    nonisolated fileprivate static func mergedStreams(primary: [DASHStream]?,
        secondary: [DASHStream]?) -> [DASHStream]? {
        var result = primary ?? []
        var seen = Set(result.map(streamKey))
        for stream in secondary ?? [] where seen.insert(streamKey(stream)).inserted { result.append(stream) }
        return result.isEmpty ? nil : result
    }
    // Only inside one decoded response: preserve backup addresses belonging to
    // exactly the same declared representation and literal signed primary.
    // The cross-response mergingStreams transaction keeps its old behavior.
    nonisolated fileprivate static func decodedStreams(primary: [DASHStream]?,
        secondary: [DASHStream]?) -> [DASHStream]? {
        var result: [DASHStream] = []
        var seen = Set<Data>()
        func append(_ stream: DASHStream, isSecondary: Bool) {
            if let index = result.firstIndex(where: { $0.hasSameDeclaredRepresentation(as: stream) }) {
                result[index] = result[index].addingDeclaredBackups(from: stream)
                return
            }
            // Keep legacy primary order and secondary collision policy.
            let inserted = seen.insert(Data(streamKey(stream).utf8)).inserted
            if !isSecondary || inserted { result.append(stream) }
        }
        for stream in primary ?? [] { append(stream, isSecondary: false) }
        for stream in secondary ?? [] { append(stream, isSecondary: true) }
        return result.isEmpty ? nil : result
    }
    nonisolated private static func streamKey(_ s: DASHStream) -> String {
        "\(s.id ?? 0)|\(s.codecs ?? "")|\(s.mimeType ?? "")|\(s.baseURL)"
    }
}

nonisolated extension DASHInfo: Decodable {
    enum CodingKeys: String, CodingKey { case duration, video, audio, dolby, flac }
    enum NestedMediaCodingKeys: String, CodingKey { case audio, video }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        duration = c.lossyInt(.duration)
        let dolby = try? c.nestedContainer(keyedBy: NestedMediaCodingKeys.self, forKey: .dolby)
        video = Self.decodedStreams(primary: try c.opt(.video), secondary: try dolby?.opt(.video))
        let flacAudio: DASHStream? = try (try? c.nestedContainer(keyedBy: NestedMediaCodingKeys.self,
            forKey: .flac))?.opt(.audio)
        let dolbyAudio: [DASHStream]? = try dolby?.opt(.audio)
        audio = Self.decodedStreams(primary: (flacAudio.map { [$0] } ?? []) + (dolbyAudio ?? []),
            secondary: try c.opt(.audio))
    }
}

nonisolated struct DASHStream: Decodable, Hashable, Sendable {
    let id: Int?
    let baseURL: String
    let backupURL: [String]?
    let bandwidth: Int?
    let codecs: String?
    let codecid, width, height: Int?
    let frameRate, mimeType: String?
    let segmentBase: DASHSegmentBase?
    enum CodingKeys: String, CodingKey {
        case id, bandwidth, codecs, codecid, width, height, mimeType, frameRate, mimeTypeAlt = "mime_type"
        case baseURL = "baseUrl", baseURLAlt = "base_url", backupURL = "backupUrl", backupURLAlt = "backup_url"
        case frameRateAlt = "frame_rate", segmentBase = "SegmentBase", segmentBaseAlt = "segment_base"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lossyInt(.id)
        // Missing/null/empty aliases are distinct from a present, malformed
        // value. A malformed or conflicting primary cannot authorize backups
        // attributed to that alias, even when the other primary is valid.
        func primaryAlias(_ key: CodingKeys) -> (value: String?, malformed: Bool) {
            do {
                let value: String? = try c.opt(key)
                return (value, false)
            } catch { return (nil, true) }
        }
        let camel = primaryAlias(.baseURL)
        let snake = primaryAlias(.baseURLAlt)
        let camelPrimary = camel.value.flatMap { $0.isEmpty ? nil : $0 }
        let snakePrimary = snake.value.flatMap { $0.isEmpty ? nil : $0 }
        if let primary = camelPrimary {
            baseURL = primary
            let camelBackups: [String]? = try c.opt(.backupURL)
            if snake.malformed || snakePrimary.map({ !primary.utf8.elementsEqual($0.utf8) }) == true {
                backupURL = camelBackups
            } else {
                let snakeBackups: [String]? = camelBackups != nil
                    ? (try? c.opt(.backupURLAlt)) : try c.opt(.backupURLAlt)
                backupURL = Self.orderedBackups(primary: primary, first: camelBackups, second: snakeBackups)
            }
        } else if let primary = snakePrimary {
            baseURL = primary
            if camel.malformed {
                backupURL = try c.opt(.backupURLAlt)
            } else {
                let camelBackups: [String]? = try c.opt(.backupURL)
                let snakeBackups: [String]? = camelBackups != nil
                    ? (try? c.opt(.backupURLAlt)) : try c.opt(.backupURLAlt)
                backupURL = Self.orderedBackups(primary: primary, first: camelBackups, second: snakeBackups)
            }
        } else {
            baseURL = try c.firstOpt(.baseURL, .baseURLAlt) ?? ""
            backupURL = try c.firstOpt(.backupURL, .backupURLAlt)
        }
        bandwidth = c.lossyInt(.bandwidth)
        codecs = try c.opt(.codecs)
        codecid = c.lossyInt(.codecid)
        width = c.lossyInt(.width)
        height = c.lossyInt(.height)
        frameRate = c.lossyStr(.frameRate, .frameRateAlt)
        mimeType = c.lossyStr(.mimeType, .mimeTypeAlt)
        segmentBase = try c.firstOpt(.segmentBase, .segmentBaseAlt)
    }
    /// Select a subset of actual server-declared signed addresses. Keep their
    /// literal strings and every representation field; never synthesize a URL.
    private init(declaredSubsetOf stream:DASHStream, primary:String, backups:[String]) {
        id=stream.id; baseURL=primary; backupURL=backups
        bandwidth=stream.bandwidth; codecs=stream.codecs; codecid=stream.codecid
        width=stream.width; height=stream.height; frameRate=stream.frameRate
        mimeType=stream.mimeType; segmentBase=stream.segmentBase
    }
    nonisolated private static func orderedBackups(primary: String, first: [String]?, second: [String]?) -> [String]? {
        guard first != nil || second != nil else { return nil }
        var seen: Set<Data> = [Data(primary.utf8)]
        return ((first ?? []) + (second ?? [])).filter { seen.insert(Data($0.utf8)).inserted }
    }
    nonisolated fileprivate func hasSameDeclaredRepresentation(as other: DASHStream) -> Bool {
        // Equal raw primary is essential: never join two signed requests even
        // if their BVID / quality / codec happen to be identical.
        id != nil && !baseURL.isEmpty && id == other.id && baseURL.utf8.elementsEqual(other.baseURL.utf8)
            && bandwidth == other.bandwidth && codecs == other.codecs && codecid == other.codecid
            && width == other.width && height == other.height && frameRate == other.frameRate
            && mimeType == other.mimeType && segmentBase == other.segmentBase
    }
    nonisolated fileprivate func addingDeclaredBackups(from other: DASHStream) -> DASHStream {
        guard hasSameDeclaredRepresentation(as: other), let backups = Self.orderedBackups(
            primary: baseURL, first: backupURL, second: other.backupURL) else { return self }
        return .init(declaredSubsetOf: self, primary: baseURL, backups: backups)
    }
    nonisolated func restrictingDeclaredURLs(to ordered:[URL])->DASHStream? {
        let raw=[baseURL]+(backupURL ?? [])
        var seen=Set<URL>()
        let strings=ordered.compactMap { url->String? in
            guard seen.insert(url).inserted else{return nil}
            return raw.first{URL(string:$0)==url}
        }
        guard strings.count==Set(ordered).count,let primary=strings.first else{return nil}
        return .init(declaredSubsetOf:self,primary:primary,backups:Array(strings.dropFirst()))
    }
    nonisolated var backupPlayURLs: [URL] { backupURL?.compactMap(URL.init(string:)) ?? [] }
    nonisolated var codecLabel: String? { Self.codecLabel(for: codecs, codecid: codecid) }
    nonisolated var isHEVCVideoCodec: Bool {
        guard let lowered = codecs?.emptyToNil?.lowercased() else { return codecid == 12 }
        return lowered.contains("hvc1") || lowered.contains("hev1") || lowered.contains("dvh1") || lowered.contains("dvhe")
    }
    nonisolated var isDolbyVisionVideoCodec: Bool {
        guard let lowered = codecs?.emptyToNil?.lowercased() else { return false }
        return lowered.contains("dvh1") || lowered.contains("dvhe")
    }
    nonisolated var isAVCVideoCodec: Bool {
        guard let lowered = codecs?.emptyToNil?.lowercased() else { return codecid == 7 }
        return lowered.contains("avc1") || lowered.contains("avc3")
    }
    nonisolated var isAV1VideoCodec: Bool {
        guard let lowered = codecs?.emptyToNil?.lowercased() else { return codecid == 13 }
        return lowered.contains("av01")
    }
    nonisolated var isAACAudioCodec: Bool { codecs?.emptyToNil?.lowercased().contains("mp4a") ?? true }
    nonisolated var isDolbyCompatibleAudioCodec: Bool {
        guard let lowered = codecs?.emptyToNil?.lowercased() else { return false }
        return lowered.contains("ec-3") || lowered.contains("ac-3")
    }
    nonisolated var isLosslessAudioCodec: Bool {
        guard let lowered = codecs?.emptyToNil?.lowercased() else { return false }
        return lowered.contains("flac") || lowered.contains("alac")
    }
    nonisolated var audioPlaybackRank: Int {
        if isAACAudioCodec { return 0 }
        if isDolbyCompatibleAudioCodec { return 1 }
        return isLosslessAudioCodec ? 2 : 3
    }
    nonisolated static func codecLabel(for codecs: String?, codecid: Int? = nil) -> String? {
        if let codecs, !codecs.isEmpty {
            let mappings: [([String], String)] = [(["dvh1", "dvhe"], "Dolby Vision"), (["hev", "hvc"], "HEVC"),
                (["av01"], "AV1"), (["avc"], "AVC"), (["mp4a"], "AAC"), (["ec-3", "ac-3"], "Dolby Audio"),
                (["flac"], "FLAC"), (["alac"], "ALAC")]
            for (tokens, label) in mappings where tokens.contains(where: { codecs.localizedCaseInsensitiveContains(
                $0) }) {
                return label
            }
            return codecs
        }
        return [7: "AVC", 12: "HEVC", 13: "AV1"][codecid ?? 0]
    }
    nonisolated var resolutionLabel: String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return "\(width)x\(height)"
    }
    nonisolated var hlsDimensions: CGSize? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }
    nonisolated var displayFrameRate: String? { Self.displayFrameRate(from: frameRate) }
    nonisolated var isHardwareDecodingCompatibleVideo: Bool {
        if isAV1VideoCodec { return PlaybackCodecPolicy.canDecodeAV1 }
        if isHEVCVideoCodec { return PlaybackCodecPolicy.canDecodeHEVC }
        if PlaybackCodecPolicy.requiresHEVCPlayback, !PlaybackCodecPolicy.allowsNonHEVCHardwareFallback { return false }
        guard let lowered = codecs?.emptyToNil?.lowercased() else { return codecid == 7 }
        return lowered.contains("avc1") || lowered.contains("avc3") || lowered.contains("dvh1") || lowered.contains("dvhe")
    }
    nonisolated var isHardwareDecodingCompatibleAudio: Bool {
        if PlaybackCodecPolicy.requiresAACAudioPlayback {
            return isAACAudioCodec || isDolbyCompatibleAudioCodec || isLosslessAudioCodec
        }
        guard let lowered = codecs?.emptyToNil?.lowercased() else { return true }
        return ["mp4a", "alac", "ac-3", "ec-3", "opus"].contains { lowered.contains($0) }
    }
    nonisolated static func displayFrameRate(from rawValue: String?) -> String? {
        guard let value = numericFrameRate(from: rawValue) else { return rawValue?.trimmedNil }
        let rounded = value.rounded()
        return abs(rounded - value) < 0.05
            ? String(Int(rounded)) : BiliSharedFormatting.fixedDecimal(value, fractionDigits: 1)
    }
    nonisolated static func numericFrameRate(from rawValue: String?) -> Double? {
        guard let trimmed = rawValue?.trimmedNil else { return nil }
        if let value = Double(trimmed) { return value }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let num = Double(parts[0]), let den = Double(parts[1]), den != 0 else { return nil }
        return num / den
    }
}

nonisolated struct DASHSegmentBase: Decodable, Hashable, Sendable {
    let initialization, indexRange: String?
    enum CodingKeys: String, CodingKey {
        case initialization, indexRange, initializationAlt = "Initialization", indexRangeAlt = "index_range"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        initialization = c.lossyStr(.initialization, .initializationAlt)
        indexRange = c.lossyStr(.indexRange, .indexRangeAlt)
    }
    nonisolated var initializationByteRange: HTTPByteRange? { HTTPByteRange(rawValue: initialization) }
    nonisolated var indexByteRange: HTTPByteRange? { HTTPByteRange(rawValue: indexRange) }
}

nonisolated struct HTTPByteRange: Hashable, Sendable {
    let start, endInclusive: Int64
    nonisolated var length: Int64 { max(endInclusive - start + 1, 0) }
    nonisolated init(start: Int64, endInclusive: Int64) {
        self.start = start
        self.endInclusive = endInclusive
    }
    nonisolated init?(httpHeaderValue: String?) {
        guard let normalized = httpHeaderValue?.trimmedNil?.lowercased(), normalized.hasPrefix("bytes=") else {
            return nil
        }
        let payload = String(normalized.dropFirst("bytes=".count))
        if let range = HTTPByteRange(rawValue: payload) {
            self = range
            return
        }
        let parts = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty, let suffixLength = Int64(parts[1]), suffixLength > 0 {
            self.init(start: -suffixLength, endInclusive: -1)
        } else if parts[1].isEmpty, let start = Int64(parts[0]), start >= 0 {
            self.init(start: start, endInclusive: .max)
        } else { return nil }
    }
    nonisolated init?(rawValue: String?) {
        guard let rawValue else { return nil }
        let parts = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Int64(parts[0]), let end = Int64(parts[1]), start >= 0, end >= start else {
            return nil
        }
        self.init(start: start, endInclusive: end)
    }
    nonisolated func clamped(toLength length: Int64) -> HTTPByteRange? {
        guard length > 0 else { return nil }
        if start < 0, endInclusive == -1 {
            let suffixLength = min(-start, length)
            return HTTPByteRange(start: length - suffixLength, endInclusive: length - 1)
        }
        let lower = min(max(start, 0), length - 1)
        return HTTPByteRange(start: lower, endInclusive: min(max(endInclusive, lower), length - 1))
    }
}

nonisolated struct NavUserInfo: Decodable, Sendable {
    let isLogin: Bool?
    let face, uname: String?
    let mid: Int?
    let wbiImg: WBIImage?
    let vipStatus: Int?
    var isVIP: Bool { vipStatus == 1 }
    init(isLogin: Bool?, face: String?, uname: String?, mid: Int?, wbiImg: WBIImage?, vipStatus: Int? = nil) {
        self.isLogin = isLogin
        self.face = face
        self.uname = uname
        self.mid = mid
        self.wbiImg = wbiImg
        self.vipStatus = vipStatus
    }
    enum CodingKeys: String, CodingKey { case face, uname, mid, isLogin, vipStatus, wbiImg = "wbi_img" }
}

nonisolated struct WBIImage: Decodable, Sendable {
    let imgURL, subURL: String
    enum CodingKeys: String, CodingKey { case imgURL = "img_url", subURL = "sub_url" }
}


nonisolated struct CloudHistoryReadIdentity: Hashable, Sendable {
    let accountMID, credentialVersion, privacyGeneration: Int
    let multiAccountEnabled: Bool
}
nonisolated struct CloudHistoryReadRequest: Equatable, Sendable {
    let identity: CloudHistoryReadIdentity
    let cookieHeader: String
}

nonisolated struct VideoHistoryProgress: Decodable, Hashable, Sendable {
    let progress: TimeInterval?
    let lastPlayCid: Int?
    enum CodingKeys: String, CodingKey { case progress, cid, lastPlayCid = "last_play_cid" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        progress = c.lossyDouble(.progress)
        lastPlayCid = c.lossyInt(.lastPlayCid, .cid)
    }
    func resumeTime(duration: TimeInterval?,
        minimumProgress: TimeInterval = TimeInterval(BiliSharedHistoryPolicy.defaultPlaybackHistorySyncThresholdSeconds)
    ) -> TimeInterval? {
        SharedCloudHistoryResumePolicy.eligibleTime(progress,duration:duration,minimumProgress:minimumProgress)
    }
}

nonisolated extension CloudHistoryReadRequest {
    static func make(scope: BiliRequestAccountScope, privacyGeneration: Int, incognito: Bool) -> Self? {
        let auth=scope.credential
        guard scope.purpose == .historyRead, !incognito, auth.isLoggedIn, auth.isPurposeEnabled,
              let mid=auth.accountMID, mid>0 else{return nil}
        return .init(identity:.init(accountMID:mid,credentialVersion:auth.version,privacyGeneration:privacyGeneration,
            multiAccountEnabled:scope.multiAccountEnabled),cookieHeader:auth.cookieHeader)
    }
}

nonisolated enum SharedCloudHistoryResumePolicy {
    enum Scheduling:Sendable { case boundedGrace, readyAtPlayURL }
    static func grace(_ existing: UInt64, scheduling: Scheduling) -> UInt64 {
        switch scheduling { case .boundedGrace: existing; case .readyAtPlayURL: 0 }
    }
    static func matchingCID(_ rawCID:Int?, pages:[Int]?) -> Int? {
        guard let rawCID,rawCID>0 else{return nil}
        guard let pages,!pages.isEmpty else{return rawCID}
        return pages.contains(rawCID) ? rawCID : nil
    }
    static func canUse(lastPlayCID:Int?, currentCID:Int, pages:[Int]?, allowsCIDRedirect:Bool)->Bool {
        guard let lastPlayCID,lastPlayCID>0 else{return true}
        guard let matched=matchingCID(lastPlayCID,pages:pages) else{return false}
        return allowsCIDRedirect || matched==currentCID
    }
    static func eligibleTime(_ progress:TimeInterval?,duration:TimeInterval?,minimumProgress:TimeInterval)->TimeInterval? {
        guard let progress,progress.isFinite,progress>=minimumProgress else{return nil}
        if let duration,duration>0,duration-progress<=15 || progress/duration>=0.96{return nil}
        return progress
    }
    /// A delayed same-part seek never guesses an unknown part in a multipart video.
    /// The original mobile pre-start redirect rule is still canUse(...).
    static func isExactSamePart(lastPlayCID:Int?,currentCID:Int,pages:[Int]?)->Bool {
        if (pages?.count ?? 0)>1 && (lastPlayCID ?? 0)<=0{return false}
        return canUse(lastPlayCID:lastPlayCID,currentCID:currentCID,pages:pages,allowsCIDRedirect:false)
    }
    static func sameCIDResume(_ history:VideoHistoryProgress,currentCID:Int,pages:[Int]?,duration:TimeInterval?,
        threshold:Int)->TimeInterval? {
        guard isExactSamePart(lastPlayCID:history.lastPlayCid,currentCID:currentCID,pages:pages) else{return nil}
        return history.resumeTime(duration:duration,minimumProgress:TimeInterval(threshold))
    }
    static func canApplyLate(targetCID:Int,currentCID:Int,resumeTime:TimeInterval,currentTime:TimeInterval,
        userInteracted:Bool)->Bool {
        !userInteracted && targetCID==currentCID && currentTime<resumeTime
    }
}

/// Same AID/account/privacy broker on the existing mobile actor and desktop
/// main actor. No new actor hop or duplicate ownership maps.
nonisolated struct SharedCloudHistoryReadBroker: Sendable {
    private struct Key:Hashable,Sendable { let aid:Int;let identity:CloudHistoryReadIdentity }
    private struct Pending:Sendable { let id:UUID;let task:Task<VideoHistoryProgress?,Never> }
    private struct Cached:Sendable { let data:VideoHistoryProgress;let at:TimeInterval }
    private var pending:[Key:Pending]=[:]
    private var ready:[Key:Cached]=[:]
    private let ttl:TimeInterval=120
    private let capacity=32
    func cached(aid:Int,identity:CloudHistoryReadIdentity,now:TimeInterval)->VideoHistoryProgress? {
        let key=Key(aid:aid,identity:identity)
        guard let value=ready[key],now-value.at<ttl else{return nil}
        return value.data
    }
    mutating func claim(aid:Int,identity:CloudHistoryReadIdentity,now:TimeInterval,
        make:(UUID)->Task<VideoHistoryProgress?,Never>)->Task<VideoHistoryProgress?,Never>? {
        guard aid>0 else{return nil}
        let key=Key(aid:aid,identity:identity)
        if let prior=pending[key]{return prior.task}
        if cached(aid:aid,identity:identity,now:now) != nil{return nil}
        let id=UUID(),task=make(id)
        pending[key]=Pending(id:id,task:task)
        return task
    }
    mutating func finish(aid:Int,identity:CloudHistoryReadIdentity,id:UUID,progress:VideoHistoryProgress?,
        isCurrent:Bool,now:TimeInterval)->VideoHistoryProgress? {
        let key=Key(aid:aid,identity:identity)
        guard pending[key]?.id==id else{return nil}
        pending[key]=nil
        guard isCurrent,let progress else{return nil}
        ready[key]=Cached(data:progress,at:now)
        if ready.count>capacity,let oldest=ready.min(by:{$0.value.at<$1.value.at}){ready[oldest.key]=nil}
        return progress
    }
    mutating func clearReady(){ready.removeAll()}
    mutating func cancelAll(){
        for entry in pending.values{entry.task.cancel()}
        pending.removeAll();ready.removeAll()
    }
}

nonisolated enum BiliSharedHistoryPolicy {
    static let thresholdKey = "cc.bili.playback.historySyncThresholdSeconds.v1"
    static let defaultPlaybackHistorySyncThresholdSeconds = 5
    static let supportedThresholdSeconds = [5, 10, 30]
    static let reportInterval: TimeInterval = 5
    static func normalizedThreshold(_ seconds: Int?) -> Int {
        seconds.flatMap { supportedThresholdSeconds.contains($0) ? $0 : nil }
            ?? defaultPlaybackHistorySyncThresholdSeconds
    }
    static func isEligible(progress: TimeInterval, threshold: Int, incognito: Bool) -> Bool {
        !incognito && progress.isFinite && progress >= TimeInterval(normalizedThreshold(threshold))
    }
}

/// Captured at the caller before an asynchronous upload can be enqueued.
nonisolated struct SharedPlaybackHistoryWriteOwner: Equatable, Sendable {
    let scope: BiliRequestAccountScope
    let privacyGeneration: Int
    init?(scope: BiliRequestAccountScope, privacyGeneration: Int, incognito: Bool) {
        guard scope.purpose == .historyWrite, !scope.guestModeEnabled, !incognito,
              scope.credential.isPurposeEnabled, scope.credential.isLoggedIn,
              (scope.credential.accountMID ?? 0) > 0 else { return nil }
        self.scope = scope
        self.privacyGeneration = privacyGeneration
    }
}

nonisolated struct SharedPlaybackHistoryReport: Sendable {
    let aid, cid: Int?
    let progress: TimeInterval
    let duration: TimeInterval?
    let bvid: String?
    let pgcSeasonID, pgcEpisodeID: Int?
    init(aid: Int?, cid: Int?, progress: TimeInterval, duration: TimeInterval?, bvid: String?,
         pgcSeasonID: Int?, pgcEpisodeID: Int?) {
        self.aid = aid; self.cid = cid; self.progress = progress; self.duration = duration
        self.bvid = bvid?.trimmedNil
        self.pgcSeasonID = (pgcSeasonID ?? 0) > 0 ? pgcSeasonID : nil
        self.pgcEpisodeID = (pgcEpisodeID ?? 0) > 0 ? pgcEpisodeID : nil
    }
    private var isPGC: Bool { pgcSeasonID != nil || pgcEpisodeID != nil }
    private func commonFields(timeKey: String) throws -> [String: String] {
        guard progress.isFinite, progress < Double(Int.max) else { throw BiliAPIError.missingPayload }
        var body = [timeKey: String(Int(max(0, progress))), "type": isPGC ? "4" : "3"]
        if let cid, cid > 0 { body["cid"] = String(cid) }
        if let pgcEpisodeID { body["epid"] = String(pgcEpisodeID) }
        if let pgcSeasonID { body["sid"] = String(pgcSeasonID) }
        return body
    }
    func heartbeat(csrf: String) throws -> (body: [String: String], referer: String) {
        var body = try commonFields(timeKey: "played_time")
        body["csrf"] = csrf
        let referer: String
        if isPGC {
            if let aid, aid > 0 { body["aid"] = String(aid) }
            if let bvid, !bvid.hasPrefix("ep"), !bvid.hasPrefix("ss") { body["bvid"] = bvid }
            referer = pgcEpisodeID.map { "https://www.bilibili.com/bangumi/play/ep\($0)" }
                ?? pgcSeasonID.map { "https://www.bilibili.com/bangumi/play/ss\($0)" }
                ?? "https://www.bilibili.com/bangumi/play/"
        } else if let bvid {
            body["bvid"] = bvid
            referer = "https://www.bilibili.com/video/\(bvid)"
        } else if let aid, aid > 0 {
            body["aid"] = String(aid)
            referer = "https://www.bilibili.com/video/av\(aid)"
        } else { throw BiliAPIError.missingPayload }
        return (body, referer)
    }
    func reportFields(csrf: String? = nil, accessKey: String? = nil) throws -> [String: String] {
        guard let aid, aid > 0 else { throw BiliAPIError.missingPayload }
        var body = try commonFields(timeKey: "progress")
        body["aid"] = String(aid)
        if let duration, duration.isFinite, duration > 0, duration < Double(Int.max) { body["duration"] = String(Int(duration)) }
        if let csrf {
            body["csrf"] = csrf; body["gaia_source"] = "web_normal"; body["ga"] = "1"
        } else if let accessKey {
            body["access_key"] = accessKey; body["gaia_source"] = "app_normal"
        }
        return body
    }
}

nonisolated struct SharedPlaybackHistorySubmission: Sendable {
    enum Route: Sendable, Equatable { case heartbeat, webHistory, appHistory }
    let route: Route
    let fields: [String: String]
    let referer: String
    var path: String { route == .heartbeat ? "/x/click-interface/web/heartbeat" : "/x/v2/history/report" }
    var profile: BiliAppSigner.Profile? { route == .appHistory ? .androidLogin : nil }
    func encodedBody() throws -> Data {
        let signed = profile.map { BiliAppSigner.sign(fields, profile: $0) } ?? fields
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return try Data(signed.sorted(by: { $0.key < $1.key }).map { key, value in
            guard let k = key.addingPercentEncoding(withAllowedCharacters: allowed),
                  let v = value.addingPercentEncoding(withAllowedCharacters: allowed) else { throw BiliAPIError.invalidURL }
            return "\(k)=\(v)"
        }.joined(separator: "&").utf8)
    }
}

nonisolated extension SharedPlaybackHistoryReport {
    /// Same bounded submission sequence for any authenticated platform adapter.
    /// Adapters still must validate the captured owner at the actual transport
    /// admission and after completion, not just at this control-flow boundary.
    func submit(owner: SharedPlaybackHistoryWriteOwner,
        validate: @Sendable () async throws -> Void,
        send: @Sendable (SharedPlaybackHistorySubmission) async throws -> Void) async throws {
        try await validate()
        let auth = owner.scope.credential
        var webError: Error?
        if let csrf = auth.csrfToken, !csrf.isEmpty {
            do {
                let request = try heartbeat(csrf: csrf)
                try await send(.init(route: .heartbeat, fields: request.body, referer: request.referer))
                return
            } catch {
                try await validate()
                guard Self.permitsEndpointFallback(error) else { throw error }
                webError = error
                if let aid, aid > 0 {
                    do {
                        try await send(.init(route: .webHistory, fields: reportFields(csrf: csrf),
                            referer: "https://www.bilibili.com"))
                        return
                    } catch {
                        try await validate()
                        guard Self.permitsEndpointFallback(error) else { throw error }
                        webError = error
                    }
                }
            }
        }
        if let aid, aid > 0, let accessKey = auth.accessKey, !accessKey.isEmpty {
            try await validate()
            try await send(.init(route: .appHistory, fields: reportFields(accessKey: accessKey),
                referer: "https://space.bilibili.com"))
            return
        }
        throw webError ?? BiliAPIError.missingSESSDATA
    }

    private static func permitsEndpointFallback(_ error: Error) -> Bool {
        // Never replay an uncertain POST or work around risk/auth rejection.
        guard case BiliAPIError.api(let code, _) = error else { return false }
        return [-1, -404, -500, -502, -503, -504, 404, 405, 500, 502, 503, 504].contains(code)
    }
}
/// One latest progress upload per visible playback coordinator/window, without
/// a timer or a task per native controls poll. Logical media identity is part of the gate.
@MainActor final class SharedPlaybackHistoryProgressLane {
    private struct Last {
        let owner: SharedPlaybackHistoryWriteOwner
        let aid, cid, pgcSeasonID, pgcEpisodeID: Int?
        let bvid: String?
        let seconds, at: TimeInterval
        func matches(_ report: SharedPlaybackHistoryReport, owner: SharedPlaybackHistoryWriteOwner) -> Bool {
            self.owner == owner && aid == report.aid && cid == report.cid && bvid == report.bvid
                && pgcSeasonID == report.pgcSeasonID && pgcEpisodeID == report.pgcEpisodeID
        }
    }
    private var last: Last?
    private var task: Task<Void, Never>?

    @discardableResult func submit(_ report: SharedPlaybackHistoryReport, owner: SharedPlaybackHistoryWriteOwner,
        threshold: Int, at now: TimeInterval = ProcessInfo.processInfo.systemUptime, force: Bool = false,
        send: @escaping @Sendable (SharedPlaybackHistoryReport, SharedPlaybackHistoryWriteOwner) async -> Void) -> Bool {
        guard BiliSharedHistoryPolicy.isEligible(progress: report.progress, threshold: threshold, incognito: false),
              now.isFinite else { return false }
        let seconds = report.progress.rounded(.down)
        if let last, last.matches(report, owner: owner) {
            guard seconds != last.seconds,
                  force || now - last.at >= BiliSharedHistoryPolicy.reportInterval else { return false }
        }
        last = Last(owner: owner, aid: report.aid, cid: report.cid, pgcSeasonID: report.pgcSeasonID,
            pgcEpisodeID: report.pgcEpisodeID, bvid: report.bvid, seconds: seconds, at: now)
        task?.cancel()
        task = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return }
            await send(report, owner)
        }
        return true
    }

    func cancel(preservingLast: Bool = false) {
        task?.cancel(); task = nil
        if !preservingLast { last = nil }
    }
    deinit { task?.cancel() }
}

nonisolated extension PlayURLData {
    nonisolated func mergingPlayableStreams(from other: PlayURLData) -> PlayURLData {
        PlayURLData(code: code ?? other.code, message: message ?? other.message, durl: durl ?? other.durl,
            dash: dash?.mergingStreams(from: other.dash) ?? other.dash,
            quality: durl == nil && other.durl != nil ? (other.quality ?? quality) : (quality ?? other.quality),
            acceptQuality: mergedQualities(primary: acceptQuality, secondary: other.acceptQuality),
            acceptDescription: mergedDescriptions(metadata: other),
            supportFormats: mergedSupportFormats(primary: supportFormats, secondary: other.supportFormats),
            lastPlayTime: lastPlayTime ?? other.lastPlayTime, lastPlayCID: lastPlayCID ?? other.lastPlayCID)
    }
    nonisolated func withoutAudioRecoveryLaneOrigin()->PlayURLData {
        var copy=self;copy.audioRecoveryLaneOrigin=nil;return copy
    }
    nonisolated func removingHistoryMetadata() -> PlayURLData {
        PlayURLData(
            code: code, message: message, durl: durl, dash: dash, quality: quality, acceptQuality: acceptQuality,
            acceptDescription: acceptDescription, supportFormats: supportFormats, lastPlayTime: nil, lastPlayCID: nil,
            verifiedStartupFallback: verifiedStartupFallback,startupCIDBoundIdentity:startupCIDBoundIdentity,
            audioRecoveryLaneOrigin:audioRecoveryLaneOrigin)
    }
    nonisolated func resumeTime(duration: TimeInterval?,
        minimumProgress: TimeInterval = TimeInterval(BiliSharedHistoryPolicy.defaultPlaybackHistorySyncThresholdSeconds)
    ) -> TimeInterval? {
        guard let lastPlayTime, lastPlayTime > 0 else { return nil }
        let seconds = (duration.map { lastPlayTime <= $0 + 1 } == true) ? lastPlayTime : lastPlayTime / 1000
        guard seconds >= minimumProgress else { return nil }
        if let duration, duration > 0, duration - seconds <= 15 || seconds / duration >= 0.96 { return nil }
        return seconds
    }
    nonisolated var hasPlayableStreamPayload: Bool { playVariants.contains(where: \.isPlayable) }
    nonisolated var hasAnyPlayURLPayload: Bool {
        durl?.contains { $0.playURL != nil } == true
            || dash?.video?.contains { $0.playURL != nil } == true
            || dash?.audio?.contains { $0.playURL != nil } == true
    }
    nonisolated var rawPlayURLSummary: String {
        let v = dash?.video ?? []
        let a = dash?.audio ?? []
        return "dashVideo=\(v.count) dolby=\(v.filter(\.isDolbyVisionVideoCodec).count)"
            + " hevc=\(v.filter(\.isHEVCVideoCodec).count) av1=\(v.filter(\.isAV1VideoCodec).count)"
            + " avc=\(v.filter(\.isAVCVideoCodec).count) dashAudio=\(a.count)"
            + " aac=\(a.filter(\.isAACAudioCodec).count)"
            + " dolbyAudio=\(a.filter(\.isDolbyCompatibleAudioCodec).count) durl=\(durl?.count ?? 0)"
    }
    nonisolated var highestPlayableQuality: Int { playVariants.filter(\.isPlayable).map(\.quality).max() ?? 0 }
    nonisolated func hasPlayableQuality(_ quality: Int) -> Bool {
        playVariants.contains { $0.satisfiesPreferredQuality(quality) }
    }
    nonisolated func hasMediaPayloadQuality(_ quality: Int) -> Bool {
        playVariants.contains { $0.quality == quality && $0.videoURL != nil && ($0.audioURL != nil
            || $0.videoStream == nil) }
    }
    nonisolated func hasPlayableMediaQuality(_ quality: Int) -> Bool {
        canonicalVariantProjection().hasPlayableMediaQuality(quality)
    }
    /// Immutable, synchronous single-pass projection of `playVariants` for one exact
    /// policy scope. Must remain strictly local to a synchronous scope: never cache
    /// across `await` boundaries and never reuse across differing policies.
    nonisolated struct CanonicalVariantProjection: Sendable {
        nonisolated struct Policy: Equatable, Sendable {
            let cdnPreference: PlaybackCDNPreference
            let codecPreference: VideoCodecPreference
            let requiresHardwareDecode: Bool
            let prefersBackupAudioURL: Bool
            let declaredNetwork: SharedDeclaredPlaybackNetworkSelection?
            let isCellularNetwork: Bool
            let excludeBiliMCDN: Bool

            init(
                cdnPreference: PlaybackCDNPreference,
                codecPreference: VideoCodecPreference,
                requiresHardwareDecode: Bool,
                prefersBackupAudioURL: Bool,
                declaredNetwork: SharedDeclaredPlaybackNetworkSelection?,
                isCellularNetwork: Bool,
                excludeBiliMCDN: Bool? = nil
            ) {
                self.cdnPreference = cdnPreference
                self.codecPreference = codecPreference
                self.requiresHardwareDecode = requiresHardwareDecode
                self.prefersBackupAudioURL = prefersBackupAudioURL
                self.declaredNetwork = declaredNetwork
                self.isCellularNetwork = isCellularNetwork
                self.excludeBiliMCDN = excludeBiliMCDN
                    ?? declaredNetwork?.excludeBiliMCDN
                    ?? SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
            }

            static func currentDefault() -> Self {
                Self(
                    cdnPreference: .automatic,
                    codecPreference: VideoCodecPreference.stored(),
                    requiresHardwareDecode: PlaybackHardwareDecodePolicy.stored(),
                    prefersBackupAudioURL: PlaybackAudioURLPolicy.stored(),
                    declaredNetwork: nil,
                    isCellularNetwork: CellularBiliTrafficCompatibility.currentState.isCellularNetwork)
            }
        }
        nonisolated struct VerifiedFallbackCandidate: Sendable {
            let selectedQuality: Int
            let variant: PlayVariant
            let videoStream: DASHStream
            let audioStream: DASHStream
        }

        let policy: Policy
        let variants: [PlayVariant]
        let explicitlyAdvertisedQualities: Set<Int>
        let advertisedQualities: Set<Int>

        init(
            data: PlayURLData,
            policy: Policy,
            buildVariants: ((PlayURLData, Policy) -> [PlayVariant])? = nil
        ) {
            self.policy = policy
            if let buildVariants {
                self.variants = buildVariants(data, policy)
            } else {
                self.variants = data.playVariants(
                    cdnPreference: policy.cdnPreference,
                    codecPreference: policy.codecPreference,
                    requiresHardwareDecode: policy.requiresHardwareDecode,
                    prefersBackupAudioURL: policy.prefersBackupAudioURL,
                    declaredNetwork: policy.declaredNetwork,
                    isCellularNetwork: policy.isCellularNetwork,
                    excludeBiliMCDN: policy.excludeBiliMCDN)
            }
            let explicit = Set((data.acceptQuality ?? []) + (data.supportFormats ?? []).compactMap(\.quality))
            self.explicitlyAdvertisedQualities = explicit
            self.advertisedQualities = explicit.isEmpty
                ? Set((data.dash?.video ?? []).compactMap(\.id) + [data.quality].compactMap { $0 })
                : explicit
        }

        var isEmpty: Bool { variants.isEmpty }
        var hasPlayableStreamPayload: Bool { variants.contains(where: \.isPlayable) }
        var highestPlayableQuality: Int { variants.filter(\.isPlayable).map(\.quality).max() ?? 0 }

        func hasPlayableQuality(_ quality: Int) -> Bool {
            variants.contains { $0.satisfiesPreferredQuality(quality) }
        }
        func hasMediaPayloadQuality(_ quality: Int) -> Bool {
            variants.contains { $0.quality == quality && $0.videoURL != nil && ($0.audioURL != nil || $0.videoStream == nil) }
        }
        func hasPlayableMediaQuality(_ quality: Int) -> Bool {
            hasPlayableQuality(quality) && hasMediaPayloadQuality(quality)
        }
        func hasExplicitlyUnavailableQuality(_ quality: Int) -> Bool {
            !explicitlyAdvertisedQualities.isEmpty && !explicitlyAdvertisedQualities.contains(quality)
        }
        func shouldRefetchForPreferredQuality(_ quality: Int) -> Bool {
            guard hasPlayableStreamPayload, !hasPlayableMediaQuality(quality) else { return false }
            return advertisedQualities.isEmpty || advertisedQualities.contains(quality)
        }
        func startupCandidateQuality(requestedQuality: Int) -> Int? {
            variants.filter { variant in
                variant.isPlayable && variant.quality <= requestedQuality
                    && (variant.quality < requestedQuality || variant.satisfiesPreferredQuality(requestedQuality))
            }.map(\.quality).max()
        }
        func firstPlayableVariant(quality: Int) -> PlayVariant? {
            variants.first(where: { $0.isPlayable && $0.quality == quality })
        }
        func hasPlayableAdvertisedHFRFallback(quality: Int, codecFamily: VideoCodecFamily? = nil) -> Bool {
            guard quality == 116 || quality == 74 else { return false }
            func isRemoteURL(_ url: URL?) -> Bool {
                guard let url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
                    return false
                }
                return url.host?.isEmpty == false
            }
            return variants.contains { variant in
                guard variant.quality == quality, variant.isHardwareDecodingCompatible, isRemoteURL(variant.videoURL),
                    let video = variant.videoStream, video.id == quality,
                    variant.audioStream != nil, isRemoteURL(variant.audioURL)
                else { return false }
                return codecFamily == nil || video.videoCodecFamily == codecFamily
            }
        }
        func canUseUnavailablePreferredStartupFallback(requestedQuality: Int, isAuthoritativeSource: Bool) -> Bool {
            guard isAuthoritativeSource, hasPlayableStreamPayload,
                !shouldRefetchForPreferredQuality(requestedQuality)
            else { return false }
            if hasExplicitlyUnavailableQuality(requestedQuality) {
                guard
                    let fallbackQuality = BiliVideoQuality.supportedQualities.first(where: {
                        $0 < requestedQuality && advertisedQualities.contains($0)
                    })
                else { return false }
                return hasPlayableMediaQuality(fallbackQuality)
                    || hasPlayableAdvertisedHFRFallback(quality: fallbackQuality)
            }
            guard let fallbackQuality = BiliVideoQuality.supportedQualities.first(where: { $0 < requestedQuality }) else { return true }
            return hasPlayableMediaQuality(fallbackQuality)
        }
        func canUsePiliPlusCompatibilityResponse(requestedQuality: Int) -> Bool {
            hasPlayableMediaQuality(requestedQuality) || canUseUnavailablePreferredStartupFallback(
                requestedQuality: requestedQuality, isAuthoritativeSource: true)
        }
        func verifiedUnavailableFallbackCandidate(requestedQuality: Int) -> VerifiedFallbackCandidate? {
            guard !hasPlayableMediaQuality(requestedQuality),
                  hasExplicitlyUnavailableQuality(requestedQuality),
                  let selectedQuality = startupCandidateQuality(requestedQuality: requestedQuality),
                  selectedQuality < requestedQuality,
                  let variant = firstPlayableVariant(quality: selectedQuality),
                  let video = variant.videoStream,
                  let audio = variant.audioStream
            else { return nil }
            return VerifiedFallbackCandidate(
                selectedQuality: selectedQuality, variant: variant, videoStream: video, audioStream: audio)
        }
    }
    nonisolated func canonicalVariantProjection(
        policy: CanonicalVariantProjection.Policy,
        buildVariants: ((PlayURLData, CanonicalVariantProjection.Policy) -> [PlayVariant])? = nil
    ) -> CanonicalVariantProjection {
        CanonicalVariantProjection(data: self, policy: policy, buildVariants: buildVariants)
    }
    nonisolated func canonicalVariantProjection(
        cdnPreference: PlaybackCDNPreference = .automatic,
        codecPreference: VideoCodecPreference = VideoCodecPreference.stored(),
        requiresHardwareDecode: Bool = PlaybackHardwareDecodePolicy.stored(),
        prefersBackupAudioURL: Bool = PlaybackAudioURLPolicy.stored(),
        declaredNetwork: SharedDeclaredPlaybackNetworkSelection? = nil,
        isCellularNetwork: Bool = CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        excludeBiliMCDN: Bool? = nil,
        buildVariants: ((PlayURLData, CanonicalVariantProjection.Policy) -> [PlayVariant])? = nil
    ) -> CanonicalVariantProjection {
        CanonicalVariantProjection(
            data: self,
            policy: .init(
                cdnPreference: cdnPreference,
                codecPreference: codecPreference,
                requiresHardwareDecode: requiresHardwareDecode,
                prefersBackupAudioURL: prefersBackupAudioURL,
                declaredNetwork: declaredNetwork,
                isCellularNetwork: isCellularNetwork,
                excludeBiliMCDN: excludeBiliMCDN),
            buildVariants: buildVariants)
    }
    nonisolated var advertisedQualities: Set<Int> {
        let explicit = explicitlyAdvertisedQualities
        return explicit.isEmpty ? Set((dash?.video ?? []).compactMap(\.id) + [quality].compactMap { $0 }) : explicit
    }
    nonisolated func hasExplicitlyUnavailableQuality(_ quality: Int) -> Bool {
        let explicit = explicitlyAdvertisedQualities
        return !explicit.isEmpty && !explicit.contains(quality)
    }
    nonisolated private var explicitlyAdvertisedQualities: Set<Int> {
        Set((acceptQuality ?? []) + (supportFormats ?? []).compactMap(\.quality))
    }
    nonisolated func targetQualityAvailabilitySummary(
        _ requestedQuality: Int, cdnPreference: PlaybackCDNPreference = .automatic,
        responseProjection:CanonicalVariantProjection?=nil) -> String {
        func qualityList(_ values: [Int]) -> String {
            var seen = Set<Int>()
            let unique = values.filter { seen.insert($0).inserted }
            return unique.isEmpty ? "-" : unique.map(String.init).joined(separator: ",")
        }
        let allVideoStreams = (dash?.video ?? []).filter { $0.id != nil }
        let visible = allVideoStreams.prefix(8).map { s in
            let codec = s.codecs?.replacingOccurrences(of: " ", with: "") ?? "-"
            let payload = s.playURL(cdnPreference: cdnPreference) == nil ? "noURL" : "url"
            let hw = s.isHardwareDecodingCompatibleVideo ? "hw" : "noHW"
            return "q\(s.id.map(String.init) ?? "-"):\(codec)@\(s.displayFrameRate ?? "?")/\(s.resolutionLabel ?? "?")/\(payload)/\(hw)"
        }
        let omitted = max(allVideoStreams.count - visible.count, 0)
        let dashSummary = visible.isEmpty ? "-" : visible.joined(separator: ",") + (omitted > 0 ? ",+\(omitted)" : "")
        let targetStreams = allVideoStreams.filter { $0.id == requestedQuality }
        let targetRates = targetStreams.compactMap { DASHStream.numericFrameRate(from: $0.frameRate) }
        let isPlayable = responseProjection?.hasPlayableMediaQuality(requestedQuality)
            ?? hasPlayableMediaQuality(requestedQuality)
        let explicitlyUnavailable = responseProjection?.hasExplicitlyUnavailableQuality(requestedQuality)
            ?? hasExplicitlyUnavailableQuality(requestedQuality)
        let reason =
            if isPlayable { "playable" }
            else if explicitlyUnavailable { "notAdvertised" }
            else if targetStreams.isEmpty { "noVideoStream" }
            else if !targetStreams.contains(where: { $0.playURL(cdnPreference: cdnPreference) != nil }) { "videoURLMissing" }
            else if targetStreams.allSatisfy({ !$0.isHardwareDecodingCompatibleVideo }) { "hardwareFiltered" }
            else if !targetRates.isEmpty && targetRates.allSatisfy({ $0 < 50 }) { "notHighFrameRate" }
            else if targetRates.isEmpty { "frameRateUnknown" }
            else if dash?.bestAudioStream?.playURL(cdnPreference: cdnPreference) == nil { "audioMissing" }
            else { "codecOrPairingFiltered" }
        let accept = qualityList(acceptQuality ?? [])
        let support = qualityList((supportFormats ?? []).compactMap(\.quality))
        return "targetAvailability target=\(requestedQuality) accept=\(accept) support=\(support) dash=\(dashSummary) playable=\(isPlayable ? "yes" : "no") reason=\(reason)"
    }
    nonisolated func shouldRefetchForPreferredQuality(_ quality: Int) -> Bool {
        canonicalVariantProjection().shouldRefetchForPreferredQuality(quality)
    }
    nonisolated var playVariants: [PlayVariant] { playVariants(cdnPreference: .automatic) }
    nonisolated func playVariants(cdnPreference: PlaybackCDNPreference) -> [PlayVariant] {
        playVariants(cdnPreference: cdnPreference, codecPreference: VideoCodecPreference.stored(),
            requiresHardwareDecode: PlaybackHardwareDecodePolicy.stored(),
            prefersBackupAudioURL: PlaybackAudioURLPolicy.stored())
    }
    nonisolated func playVariants(cdnPreference: PlaybackCDNPreference, codecPreference: VideoCodecPreference,
        requiresHardwareDecode: Bool = PlaybackHardwareDecodePolicy.defaultValue,
        prefersBackupAudioURL: Bool = PlaybackAudioURLPolicy.stored(),
        declaredNetwork: SharedDeclaredPlaybackNetworkSelection? = nil,
        isCellularNetwork: Bool = CellularBiliTrafficCompatibility.currentState.isCellularNetwork,
        excludeBiliMCDN: Bool? = nil) -> [PlayVariant] {
        let effectiveExcludeBiliMCDN = excludeBiliMCDN
            ?? declaredNetwork?.excludeBiliMCDN
            ?? SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()
        // The shared variant builder supports a signed-only manual route resolver.
        // Existing callers retain legacy behavior until explicitly migrated.
        func videoURL(_ stream: DASHStream) -> URL? {
            if let declaredNetwork {
                let candidate = declaredNetwork.declaredManualURL(primary: URL(string: stream.baseURL),
                    backups: stream.backupPlayURLs, isCellularNetwork: isCellularNetwork)
                return candidate.flatMap {
                    SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(
                        $0, excludeBiliMCDN: effectiveExcludeBiliMCDN) ? $0 : nil
                }
            }
            return cdnPreference.preferredURLs(
                primary: URL(string: stream.baseURL),
                backups: stream.backupPlayURLs,
                isCellularNetwork: isCellularNetwork,
                excludeBiliMCDN: effectiveExcludeBiliMCDN
            ).primary
        }
        func audioURL(_ stream: DASHStream) -> URL? {
            if let declaredNetwork {
                let candidate = declaredNetwork.declaredManualURL(primary: URL(string: stream.baseURL),
                    backups: stream.backupPlayURLs, prefersBackup: prefersBackupAudioURL,
                    isCellularNetwork: isCellularNetwork)
                return candidate.flatMap {
                    SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(
                        $0, excludeBiliMCDN: effectiveExcludeBiliMCDN) ? $0 : nil
                }
            }
            let audioPreference: PlaybackCDNPreference = prefersBackupAudioURL ? .backupURL : cdnPreference
            return audioPreference.preferredURLs(
                primary: URL(string: stream.baseURL),
                backups: stream.backupPlayURLs,
                isCellularNetwork: isCellularNetwork,
                excludeBiliMCDN: effectiveExcludeBiliMCDN
            ).primary
        }
        let bestAudio = DASHInfo.firstRoutableAudio(
            in: dash?.rankedAudioStreams ?? [],
            fallbackAllowed: { url in
                declaredNetwork != nil || !cdnPreference.isManualHost || cdnPreference.matchesHost(url.host)
            },
            resolveURL: audioURL)
        let videosByQuality = Dictionary(grouping: dash?.video ?? [], by: { $0.id ?? 0 })
        let descriptions = Dictionary(zip(acceptQuality ?? [], acceptDescription ?? []), uniquingKeysWith: { first, _ in first })
        let supportByQuality = (supportFormats ?? []).reduce(into: [Int: PlaySupportFormat]()) { result, format in
            if let q = format.quality, result[q] == nil { result[q] = format }
        }
        var orderedQualities = [Int]()
        func appendQuality(_ q: Int?) { if let q, !orderedQualities.contains(q) { orderedQualities.append(q) } }
        supportFormats?.forEach { appendQuality($0.quality) }
        acceptQuality?.forEach(appendQuality)
        dash?.video?.forEach { appendQuality($0.id) }
        if orderedQualities.isEmpty { appendQuality(quality) }
        var variants = [PlayVariant]()
        for q in orderedQualities {
            let support = supportByQuality[q]
            let candidates = (videosByQuality[q] ?? []).filter { stream in
                stream.isHardwareDecodingCompatibleVideo && (!effectiveExcludeBiliMCDN || videoURL(stream).map { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:effectiveExcludeBiliMCDN) } == true)
            }
            guard let stream = DashStreamDispatcher.selectBestStream(
                from: candidates, preference: codecPreference, resolveURL: videoURL, canPromoteHighFrameRate: { candidate in
                    guard let url = videoURL(candidate),
                          url.scheme?.lowercased() == "https",
                          BiliDeclaredMediaPolicy.isUsableDeclaredURL(url) else { return false }
                    return declaredNetwork != nil || !cdnPreference.isManualHost || cdnPreference.matchesHost(url.host)
                }),
                let streamURL = videoURL(stream), let bestAudio
            else { continue }
            let rawTitle = support?.title ?? descriptions[q]
            variants.append(
                PlayVariant(
                    quality: q, title: rawTitle ?? BiliVideoQuality.title(for: q), videoURL: streamURL,
                        audioURL: bestAudio.url,
                    videoStream: stream, audioStream: bestAudio.stream, codec: stream.codecLabel ?? support?.codecLabel,
                    resolution: stream.resolutionLabel, frameRate: stream.frameRate, bandwidth: stream.bandwidth,
                    isHDR: Self.isHDR(quality: q, title: rawTitle), badge: support?.badge))
        }
        if (!requiresHardwareDecode || !variants.contains(where: \.isPlayable)), let durl, !durl.isEmpty {
            let q = quality ?? orderedQualities.first ?? 0
            let support = supportByQuality[q]
            let rawTitle = support?.title ?? descriptions[q]
            let title = rawTitle ?? BiliVideoQuality.title(for: q)
            for item in durl {
                let selectedURL: URL?
                if let declaredNetwork {
                    let candidate = declaredNetwork.declaredManualURL(primary: URL(string: item.url),
                        backups: item.backupURL?.compactMap(URL.init(string:)) ?? [],
                        isCellularNetwork: isCellularNetwork)
                    selectedURL = candidate.flatMap {
                        SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL(
                            $0, excludeBiliMCDN: effectiveExcludeBiliMCDN) ? $0 : nil
                    }
                } else {
                    selectedURL = cdnPreference.preferredURLs(
                        primary: URL(string: item.url),
                        backups: item.backupURL?.compactMap(URL.init(string:)) ?? [],
                        isCellularNetwork: isCellularNetwork,
                        excludeBiliMCDN: effectiveExcludeBiliMCDN
                    ).primary
                }
                guard let streamURL = selectedURL,
                    !variants.contains(where: { $0.videoURL == streamURL })
                else { continue }
                variants.append(
                    PlayVariant(
                        quality: q, title: title, videoURL: streamURL, audioURL: nil, videoStream: nil,
                            audioStream: nil,
                        codec: support?.codecLabel, resolution: nil, frameRate: nil, bandwidth: nil,
                        isHDR: Self.isHDR(quality: q, title: rawTitle), badge: support?.badge))
            }
        }
        for q in orderedQualities where q > 0 && !variants.contains(where: { $0.quality == q }) {
            let support = supportByQuality[q]
            let advertised = videosByQuality[q] ?? []
            let rep = DashStreamDispatcher.selectBestStream(
                from: advertised.filter { !requiresHardwareDecode || $0.isHardwareDecodingCompatibleVideo },
                preference: codecPreference)
            let rawTitle = support?.title ?? descriptions[q]
            variants.append(
                PlayVariant(
                    quality: q, title: rawTitle ?? BiliVideoQuality.title(for: q), videoURL: nil, audioURL: nil,
                    videoStream: rep, audioStream: nil, codec: rep?.codecLabel ?? support?.codecLabel,
                    resolution: rep?.resolutionLabel, frameRate: rep?.frameRate, bandwidth: rep?.bandwidth,
                    isHDR: Self.isHDR(quality: q, title: rawTitle), badge: support?.badge,
                    isAvailabilityPending: advertised.isEmpty))
        }
        return variants
    }
    nonisolated func videoListenAudioVariants(cdnPreference: PlaybackCDNPreference,
        prefersBackupAudioURL: Bool = PlaybackAudioURLPolicy.stored()) -> [VideoListenAudioVariant] {
        var seen = Set<String>()
        let preference: PlaybackCDNPreference = prefersBackupAudioURL ? .backupURL : cdnPreference
        return (dash?.audio ?? []).filter(\.isHardwareDecodingCompatibleAudio).compactMap { stream in
            guard let url = stream.playURL(cdnPreference: preference) else { return nil }
            let variant = VideoListenAudioVariant(stream: stream, url: url)
            return seen.insert(variant.id).inserted ? variant : nil
        }.sorted {
            $0.kind.sortRank != $1.kind.sortRank
                ? $0.kind.sortRank < $1.kind.sortRank : ($0.stream.bandwidth ?? 0) > ($1.stream.bandwidth ?? 0)
        }
    }
    nonisolated private static func isHDR(quality: Int, title: String?) -> Bool {
        quality == 129 || quality == 125 || quality == 126 || title?.localizedCaseInsensitiveContains("HDR") == true
            || title?.localizedCaseInsensitiveContains("Vivid") == true || title?.contains("杜比视界") == true
    }
    nonisolated private func mergedQualities(primary: [Int]?, secondary: [Int]?) -> [Int]? {
        var result = [Int]()
        for q in (secondary ?? []) + (primary ?? []) where !result.contains(q) { result.append(q) }
        return result.isEmpty ? nil : result
    }
    nonisolated private func mergedDescriptions(metadata: PlayURLData) -> [String]? {
        let primary = Dictionary(zip(acceptQuality ?? [], acceptDescription ?? []), uniquingKeysWith: { first, _ in first })
        let secondary = Dictionary(zip(metadata.acceptQuality ?? [],
            metadata.acceptDescription ?? []), uniquingKeysWith: { first, _ in first })
        guard let qualities = mergedQualities(primary: acceptQuality, secondary: metadata.acceptQuality) else {
            return acceptDescription ?? metadata.acceptDescription
        }
        return qualities.map { primary[$0] ?? secondary[$0] ?? BiliVideoQuality.title(for: $0) }
    }
    nonisolated private func mergedSupportFormats(primary: [PlaySupportFormat]?, secondary: [PlaySupportFormat]?)
        -> [PlaySupportFormat]? {
        var result = [PlaySupportFormat]()
        for f in (secondary ?? []) + (primary ?? []) {
            if let q = f.quality, !result.contains(where: { $0.quality == q }) { result.append(f) }
        }
        return result.isEmpty ? nil : result
    }
}

nonisolated enum VideoListenAudioKind: String, Hashable, Sendable {
    case lossless, dolby, aac, other
    var sortRank: Int {
        switch self {
        case .lossless: 0
        case .dolby: 1
        case .aac: 2
        case .other: 3
        }
    }
}

nonisolated struct VideoListenAudioVariant: Identifiable, Hashable, Sendable {
    let stream: DASHStream
    let url: URL
    var kind: VideoListenAudioKind {
        if stream.isLosslessAudioCodec { return .lossless }
        if stream.isDolbyCompatibleAudioCodec { return .dolby }
        return stream.isAACAudioCodec ? .aac : .other
    }
    var preferenceKey: String {
        let codec = stream.codecs?.lowercased() ?? "unknown"
        return (stream.id ?? 0) > 0 ? "stream-\(stream.id!)-\(codec)" : "codec-\(codec)"
    }
    var id: String { preferenceKey }
    var title: String {
        switch kind {
        case .lossless: stream.codecLabel ?? "无损音频"
        case .dolby: "杜比音频"
        case .aac: "AAC"
        case .other: stream.codecLabel ?? "音频"
        }
    }
    var subtitle: String { [bitrateTitle, stream.codecs].compactMap { $0?.trimmedNil }.joined(separator: " · ") }
    var systemImage: String {
        switch kind {
        case .lossless: "waveform.circle"
        case .dolby: "dot.radiowaves.left.and.right"
        case .aac: "waveform"
        case .other: "speaker.wave.2"
        }
    }
    var diagnosticSummary: String {
        [title, bitrateTitle, stream.codecs].compactMap { $0?.trimmedNil }.joined(separator: " · ")
    }
    private var bitrateTitle: String? {
        guard let bw = stream.bandwidth, bw > 0 else { return nil }
        return bw >= 1_000_000
            ? "\(BiliSharedFormatting.fixedDecimal(Double(bw) / 1_000_000, fractionDigits: 2)) Mbps"
            : "\(Int((Double(bw) / 1_000).rounded())) kbps"
    }
}

nonisolated struct PlayVariant: Identifiable, Hashable, Sendable {
    nonisolated var id: String { "\(quality)-\(videoURL?.absoluteString ?? "locked")" }
    let quality: Int
    let title: String
    let videoURL, audioURL: URL?
    let videoStream, audioStream: DASHStream?
    let codec, resolution, frameRate: String?
    let bandwidth: Int?
    let isHDR: Bool
    let badge: String?
    let dynamicRangeOverride: BiliVideoDynamicRange?
    let isAvailabilityPending: Bool
    init(quality: Int, title: String, videoURL: URL?, audioURL: URL?, videoStream: DASHStream?,
        audioStream: DASHStream?, codec: String?, resolution: String?, frameRate: String?, bandwidth: Int?,
        isHDR: Bool, badge: String?, dynamicRangeOverride: BiliVideoDynamicRange? = nil,
        isAvailabilityPending: Bool = false) {
        self.quality = quality
        self.title = title
        self.videoURL = videoURL
        self.audioURL = audioURL
        self.videoStream = videoStream
        self.audioStream = audioStream
        self.codec = codec
        self.resolution = resolution
        self.frameRate = frameRate
        self.bandwidth = bandwidth
        self.isHDR = isHDR
        self.badge = badge
        self.dynamicRangeOverride = dynamicRangeOverride
        self.isAvailabilityPending = isAvailabilityPending
    }
    nonisolated func replacingAudio(stream:DASHStream,url:URL)->Self {
        .init(quality:quality,title:title,videoURL:videoURL,audioURL:url,videoStream:videoStream,
            audioStream:stream,codec:codec,resolution:resolution,frameRate:frameRate,bandwidth:bandwidth,
            isHDR:isHDR,badge:badge,dynamicRangeOverride:dynamicRangeOverride,isAvailabilityPending:isAvailabilityPending)
    }
    nonisolated var dynamicRange: BiliVideoDynamicRange {
        if let dynamicRangeOverride { return dynamicRangeOverride }
        if quality == 126 || title.contains("杜比视界") { return .dolbyVision }
        if title.localizedCaseInsensitiveContains("HLG") || badge?.localizedCaseInsensitiveContains("HLG") == true {
            return .hlg
        }
        return isHDR ? .hdr10 : .sdr
    }
    nonisolated var isPlayable: Bool { videoURL != nil && isDynamicRangePlaybackCompatible }
    nonisolated var isSelectableFromQualityMenu: Bool { isPlayable || isAvailabilityPending }
    nonisolated var isHardwareDecodingCompatible: Bool {
        guard isDynamicRangePlaybackCompatible, let videoStream, videoStream.isHardwareDecodingCompatibleVideo else {
            return false
        }
        if let audioStream, !audioStream.isHardwareDecodingCompatibleAudio { return false }
        return videoURL != nil
    }
    nonisolated private var isDynamicRangePlaybackCompatible: Bool {
        PlaybackCodecPolicy.canDecode(dynamicRange: dynamicRange)
    }
    nonisolated var isProgressiveFastStart: Bool { audioURL == nil && videoStream == nil }
    nonisolated func satisfiesPreferredQuality(_ preferredQuality: Int) -> Bool {
        guard isPlayable, quality == preferredQuality else { return false }
        guard [116, 74].contains(preferredQuality) else { return true }
        if let frameRate = DASHStream.numericFrameRate(from: frameRate) { return frameRate >= 50 }
        return title.contains("高帧") || title.contains("60") || badge?.contains("高帧") == true || badge?.contains("60") == true
    }
    nonisolated var videoAspectRatio: Double? {
        if let s = videoStream, let w = s.width, let h = s.height, w > 0, h > 0 { return Double(w) / Double(h) }
        guard let parts = resolution?.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "x"),
            parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w > 0, h > 0
        else { return nil }
        return w / h
    }
    nonisolated var isPortraitVideo: Bool { (videoAspectRatio ?? 1) < 0.9 }
    nonisolated var qualityBadge: String? {
        if quality == 129 || title.localizedCaseInsensitiveContains("Vivid") { return "HDR Vivid" }
        if quality == 126 { return "杜比" }
        return isHDR ? "HDR" : badge?.emptyToNil
    }
    nonisolated var subtitle: String {
        var parts = [resolution, frameRateLabel, bitrateLabel, codec, isHDR ? "HDR" : nil].compactMap { $0 }
        if let badge, !badge.isEmpty, !parts.contains(badge) { parts.append(badge) }
        if !isPlayable, !isAvailabilityPending { parts.append(unavailableReason) }
        return parts.joined(separator: " · ")
    }
    nonisolated var qualityMenuTitle: String {
        let base = BiliVideoQuality.title(for: quality)
        return (!isPlayable && !isAvailabilityPending) ? "\(base)（\(unavailableReason)）" : base
    }
    nonisolated var compactAccessoryTitle: String {
        BiliVideoQuality.compactTitle(for: quality, fallback: title.replacingOccurrences(of: " ", with: ""))
    }
    nonisolated private var unavailableReason: String {
        if videoURL != nil, let reason = PlaybackCodecPolicy.unsupportedDynamicRangeReason(for: dynamicRange) {
            return reason
        }
        if let videoStream, !videoStream.isHardwareDecodingCompatibleVideo { return "当前设备暂不可播" }
        return "需要登录或权限"
    }
    nonisolated private var frameRateLabel: String? {
        if let display = DASHStream.displayFrameRate(from: frameRate) { return "\(display)fps" }
        if [116, 74].contains(quality) || title.contains("高帧") || title.contains("60")
            || badge?.contains("高帧") == true || badge?.contains("60") == true
        { return "60fps" }
        return nil
    }
    nonisolated private var bitrateLabel: String? {
        guard let bw = bandwidth, bw > 0 else { return nil }
        return bw >= 1_000_000
            ? "\(BiliSharedFormatting.fixedDecimal(Double(bw) / 1_000_000, fractionDigits: 1)) Mbps"
            : "\(Int((Double(bw) / 1_000).rounded())) kbps"
    }
}

nonisolated extension PlayDURL {
    nonisolated var playURL: URL? { playURL(cdnPreference: .automatic) }
    nonisolated func playURL(cdnPreference: PlaybackCDNPreference) -> URL? {
        cdnPreference.preferredURLs(primary: URL(string: url),
            backups: backupURL?.compactMap(URL.init(string:)) ?? []).primary
    }
}

nonisolated extension DASHStream {
    nonisolated var playURL: URL? { playURL(cdnPreference: .automatic) }
    nonisolated func playURL(cdnPreference: PlaybackCDNPreference) -> URL? {
        cdnPreference.preferredURLs(primary: URL(string: baseURL), backups: backupPlayURLs).primary
    }
    nonisolated func playURL(cdnPreference: PlaybackCDNPreference, prefersBackup: Bool) -> URL? {
        playURL(cdnPreference: prefersBackup ? .backupURL : cdnPreference)
    }
    nonisolated func backupPlayURLs(cdnPreference: PlaybackCDNPreference) -> [URL] {
        cdnPreference.preferredURLs(primary: URL(string: baseURL), backups: backupPlayURLs).backups
    }
    nonisolated func backupPlayURLs(cdnPreference: PlaybackCDNPreference, prefersBackup: Bool) -> [URL] {
        backupPlayURLs(cdnPreference: prefersBackup ? .backupURL : cdnPreference)
    }
    nonisolated func playbackURLCandidates(cdnPreference: PlaybackCDNPreference,excludeBiliMCDN:Bool=SharedDeclaredPlaybackNetworkSelection.excludesBiliMCDN()) -> [URL] {
        let primary = URL(string: baseURL)
        let preferred = cdnPreference.preferredURLs(primary: primary, backups: backupPlayURLs,excludeBiliMCDN:excludeBiliMCDN)
        return (
            [preferred.primary].compactMap { $0 } + preferred.backups + [primary].compactMap { $0 } + backupPlayURLs
        )
            .filter { SharedDeclaredPlaybackNetworkSelection.allowsDeclaredMediaURL($0,excludeBiliMCDN:excludeBiliMCDN) }
            .removingDuplicates()
    }
    nonisolated func fallbackPlayURLs(cdnPreference: PlaybackCDNPreference, selectedURL: URL?) -> [URL] {
        playbackURLCandidates(cdnPreference: cdnPreference).filter { $0 != selectedURL }
    }
}


typealias DashStream = DASHStream

struct VideoCodecPreference: Identifiable, Codable, Hashable, Sendable {
    nonisolated static let storageKey = "cc.bili.playback.videoCodecPreference.v1"
    nonisolated static let preferAV1 = VideoCodecPreference(codecOrder: [.av1, .hevc, .h264])
    nonisolated static let preferHEVC = VideoCodecPreference(codecOrder: [.hevc, .h264, .av1])
    nonisolated static let fallbackWithoutAV1 = VideoCodecPreference(codecOrder: [.hevc, .h264])
    nonisolated static let forceHEVC = VideoCodecPreference(codecOrder: [.hevc])
    nonisolated static let forceH264 = VideoCodecPreference(codecOrder: [.h264])
    private nonisolated static let fallbackCodecOrder: [VideoCodecFamily] = [.hevc, .h264]
    nonisolated static func defaultPreference(supportsAV1Decode: Bool) -> VideoCodecPreference {
        // Default to HEVC-first (keeps 10-bit HDR/EDR and 4K60 3x at 90 fps); AV1 remains opt-in.
        supportsAV1Decode ? preferHEVC : fallbackWithoutAV1
    }
    nonisolated static var defaultValue: VideoCodecPreference {
        defaultPreference(supportsAV1Decode: PlaybackCodecPolicy.canDecodeAV1)
    }
    nonisolated static var auto: VideoCodecPreference { defaultValue }
    nonisolated let codecOrder: [VideoCodecFamily]
    nonisolated init(codecOrder: [VideoCodecFamily]) {
        var seen = Set<VideoCodecFamily>()
        let normalized = codecOrder.filter { $0 != .unknown && seen.insert($0).inserted }
        self.codecOrder = normalized.isEmpty ? Self.fallbackCodecOrder : normalized
    }
    nonisolated var id: String { rawValue }
    nonisolated var rawValue: String { codecOrder.map(\.storageToken).joined(separator: ",") }
    nonisolated var title: String {
        if codecOrder.count == 1, let codec = codecOrder.first { return "仅 \(codec.title)" }
        return codecOrder.map(\.title).joined(separator: " → ")
    }
    nonisolated var detail: String { "按 \(codecOrder.map(\.title).joined(separator: "、")) 的顺序自动选择；关闭的编码不会参与播放。" }
    nonisolated var forcedCodecFamily: VideoCodecFamily? { codecOrder.count == 1 ? codecOrder.first : nil }
    nonisolated var forcedUnavailableMessage: String? {
        forcedCodecFamily.map { "当前视频没有可硬解 \($0.title) 播放地址，可在设置中启用其他编码。" }
    }
    nonisolated static func stored(
        in userDefaults: UserDefaults = .standard, supportsAV1Decode: Bool = PlaybackCodecPolicy.canDecodeAV1
    ) -> VideoCodecPreference {
        let rawValue = userDefaults.string(forKey: storageKey)
        let resolvedPreference = resolvingStored(rawValue: rawValue, supportsAV1Decode: supportsAV1Decode)
        if let rawValue, rawValue != resolvedPreference.rawValue {
            userDefaults.set(resolvedPreference.rawValue, forKey: storageKey)
        }
        return resolvedPreference
    }
    /// The settings UI uses the existing validation policy without a storage write.
    nonisolated static func resolvingStored(rawValue: String?,
        supportsAV1Decode: Bool = PlaybackCodecPolicy.canDecodeAV1) -> VideoCodecPreference {
        guard let rawValue else { return defaultPreference(supportsAV1Decode: supportsAV1Decode) }
        let storedPreference: VideoCodecPreference
        switch rawValue {
        case "auto": storedPreference = defaultPreference(supportsAV1Decode: supportsAV1Decode)
        case "forceAV1", "preferAV1": storedPreference = .preferAV1
        case "forceHEVC": storedPreference = .forceHEVC
        case "forceH264": storedPreference = .forceH264
        default:
            let parsed = rawValue.split(separator: ",").compactMap { VideoCodecFamily(storageToken: String($0)) }
            storedPreference = parsed.isEmpty
                ? defaultPreference(supportsAV1Decode: supportsAV1Decode) : VideoCodecPreference(codecOrder: parsed)
        }
        return storedPreference.resolved(supportsAV1Decode: supportsAV1Decode)
    }
    nonisolated var isAvailableOnCurrentDevice: Bool { !codecOrder.contains(.av1) || PlaybackCodecPolicy.canDecodeAV1 }
    nonisolated func resolved(supportsAV1Decode: Bool) -> VideoCodecPreference {
        guard !supportsAV1Decode, codecOrder.contains(.av1) else { return self }
        let filtered = codecOrder.filter { $0 != .av1 }
        return VideoCodecPreference(codecOrder: filtered.isEmpty ? Self.fallbackCodecOrder : filtered)
    }
    nonisolated var resolvedForCurrentDevice: VideoCodecPreference {
        resolved(supportsAV1Decode: PlaybackCodecPolicy.canDecodeAV1)
    }
}

enum VideoCodecFamily: Int, CaseIterable, Codable, Identifiable, Sendable {
    case unknown = 0, h264 = 1, hevc = 2, av1 = 3
    nonisolated var id: Int { rawValue }
    nonisolated static let configurableCases: [VideoCodecFamily] = [.av1, .hevc, .h264]
    nonisolated var isAvailableOnCurrentDevice: Bool { self != .av1 || PlaybackCodecPolicy.canDecodeAV1 }
    nonisolated var title: String {
        switch self {
        case .unknown: "Unknown"
        case .h264: "H.264"
        case .hevc: "HEVC"
        case .av1: "AV1"
        }
    }
    nonisolated var storageToken: String {
        switch self {
        case .unknown: "unknown"
        case .h264: "h264"
        case .hevc: "hevc"
        case .av1: "av1"
        }
    }
    nonisolated init?(storageToken: String) {
        switch storageToken.lowercased() {
        case "h264", "avc", "avc1": self = .h264
        case "hevc", "hvc1", "hev1": self = .hevc
        case "av1", "av01": self = .av1
        default: return nil
        }
    }
    nonisolated var systemImage: String {
        switch self {
        case .unknown: "questionmark.square"
        case .h264: "rectangle.compress.vertical"
        case .hevc: "rectangle.stack"
        case .av1: "sparkles.tv"
        }
    }
    nonisolated var detail: String {
        switch self {
        case .unknown: "未知编码"
        case .h264: "兼容性最好，通常文件更大。"
        case .hevc: "画质和体积均衡，Apple 设备硬解成熟。"
        case .av1: PlaybackCodecPolicy.canDecodeAV1 ? "压缩效率更高，当前设备支持硬解。" : "当前设备不支持 AV1 硬解，已自动关闭。"
        }
    }
}

nonisolated enum DashStreamDispatcher {
    static func selectBestStream(from streams: [DashStream], preference: VideoCodecPreference,
        supportsAV1HardwareDecode: Bool = PlaybackCodecPolicy.canDecodeAV1,
        resolveURL: ((DashStream) -> URL?)? = nil,
        canPromoteHighFrameRate: (DashStream) -> Bool = { _ in true }) -> DashStream? {
        let enabledFamilies = Set(preference.codecOrder)
        let resolvedURL: (DashStream) -> URL? = { resolveURL?($0) ?? $0.url }
        let playableStreams = streams.enumerated().filter { _, stream in
            resolvedURL(stream) != nil && (stream.videoCodecFamily != .av1 || supportsAV1HardwareDecode)
                && enabledFamilies.contains(stream.videoCodecFamily)
        }
        let codecOrder = preference.codecOrder
        // The two HFR qualities use >=50 fps for exact startup acceptance. Prefer a
        // confirmed HFR representation within the same quality and enabled codec set,
        // before codec preference/bitrate ranking hides it. Keep the original order
        // when every advertised candidate is slower or has unknown FPS.
        let confirmedHFR = playableStreams.first?.element.id.flatMap { quality -> [(offset: Int, element: DashStream)]? in
            guard [116, 74].contains(quality), playableStreams.allSatisfy({ $0.element.id == quality }) else { return nil }
            return playableStreams.filter { _, stream in
                guard let fps = DASHStream.numericFrameRate(from: stream.frameRate), fps.isFinite, fps >= 50,
                      let url = resolvedURL(stream), url.scheme?.lowercased() == "https" else { return false }
                return BiliDeclaredMediaPolicy.isUsableDeclaredURL(url) && canPromoteHighFrameRate(stream)
            }
        } ?? []
        let candidates = confirmedHFR.isEmpty ? playableStreams : confirmedHFR
        return candidates.min { lhs, rhs in
            rankingKey(for: lhs.element, originalIndex: lhs.offset, codecOrder: codecOrder)
                < rankingKey(for: rhs.element, originalIndex: rhs.offset, codecOrder: codecOrder)
        }?.element
    }
    private static func rankingKey(for stream: DashStream, originalIndex: Int, codecOrder: [VideoCodecFamily]
    ) -> (Int, Int, Int, Int, Int) {
        (codecOrder.firstIndex(of: stream.videoCodecFamily) ?? codecOrder.count,
            stream.isDolbyVisionVideoCodec ? 1 : 0, stream.isHardwareDecodingCompatibleVideo ? 0 : 1,
            -(stream.bandwidth ?? 0), originalIndex)
    }
}

enum PlaybackHardwareDecodePolicy {
    nonisolated static let storageKey = "cc.bili.playback.forceHardwareDecode.v1"
    nonisolated static let defaultValue = true
    nonisolated static func stored(in userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: storageKey) as? Bool ?? defaultValue
    }
}

enum PlaybackAudioURLPolicy {
    nonisolated static let storageKey = "cc.bili.playback.prefersBackupAudioURL.v1"
    nonisolated static let defaultValue = false
    nonisolated static func stored(in userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.object(forKey: storageKey) as? Bool ?? defaultValue
    }
}

extension DASHStream {
    nonisolated init(
        id: Int?, url: URL, backupURLs: [URL] = [], bandwidth: Int? = nil, codecs: String?, codecid: Int? = nil,
        width: Int? = nil, height: Int? = nil, frameRate: String? = nil, mimeType: String? = nil,
        segmentBase: DASHSegmentBase? = nil) {
        self.id = id
        self.baseURL = url.absoluteString
        self.backupURL = backupURLs.map(\.absoluteString)
        self.bandwidth = bandwidth
        self.codecs = codecs
        self.codecid = codecid
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.mimeType = mimeType
        self.segmentBase = segmentBase
    }
    nonisolated var url: URL? { playURL }
    nonisolated var videoCodecFamily: VideoCodecFamily {
        isAV1VideoCodec ? .av1 : isHEVCVideoCodec ? .hevc : isAVCVideoCodec ? .h264 : .unknown
    }
}


extension Array where Element == URL {
    nonisolated func removingDuplicates() -> [URL] {
        var seen = Set<String>()
        return filter { seen.insert($0.absoluteString).inserted }
    }
}


nonisolated extension String {
    func normalizedBiliURL() -> String {
        if hasPrefix("//") { return "https:" + self }
        if hasPrefix("http://") {
            let rest = dropFirst(7)
            if !rest.contains("http://") { return "https://" + rest }
            return replacingOccurrences(of: "http://", with: "https://")
        }
        return self
    }
}

nonisolated struct VideoPage: Identifiable, Decodable, Hashable, Sendable {
    var id: Int { cid }
    let cid: Int
    let page: Int?
    let part: String?
    let duration: Int?
    let dimension: VideoDimension?
    let firstFrame: String?

    enum CodingKeys: String, CodingKey {
        case cid, page, part, duration, dimension
        case firstFrame = "first_frame"
    }

    init(
        cid: Int,
        page: Int? = nil,
        part: String? = nil,
        duration: Int? = nil,
        dimension: VideoDimension? = nil,
        firstFrame: String? = nil
    ) {
        self.cid = cid
        self.page = page
        self.part = part
        self.duration = duration
        self.dimension = dimension
        self.firstFrame = Self.normalizedFirstFrame(firstFrame)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cid = try container.decode(Int.self, forKey: .cid)
        page = try container.decodeIfPresent(Int.self, forKey: .page)
        part = try container.decodeIfPresent(String.self, forKey: .part)
        duration = try container.decodeIfPresent(Int.self, forKey: .duration)
        dimension = try container.decodeIfPresent(VideoDimension.self, forKey: .dimension)
        firstFrame = Self.normalizedFirstFrame(try container.decodeIfPresent(String.self, forKey: .firstFrame))
    }

    var normalizedFirstFrameURL: String? {
        Self.normalizedFirstFrame(firstFrame)
    }

    private static func normalizedFirstFrame(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.normalizedBiliURL()
    }
}

nonisolated struct VideoDimension: Codable, Hashable, Sendable {
    let width, height, rotate: Int?
    var aspectRatio: Double? {
        guard var width, var height, width > 0, height > 0 else { return nil }
        let normalizedRotate = abs(rotate ?? 0)
        if normalizedRotate == 1 || normalizedRotate == 90 || normalizedRotate == 270 {
            swap(&width, &height)
        }
        return Double(width) / Double(height)
    }
}

enum PlayerEngineError: LocalizedError {
    case missingVideoURL, missingAudioURL, unsupportedMedia
    var errorDescription: String? {
        switch self {
        case .missingVideoURL: "没有可播放的视频地址"
        case .missingAudioURL: "没有可播放的音频地址"
        case .unsupportedMedia: "当前视频流暂不支持播放"
        }
    }
}

// Shared PlayURL expiration policy. Both targets retain server-signed URLs unchanged.
extension PlayURLData {
    nonisolated var playbackMediaURLStrings: Set<String> {
        var urls = Set<String>()
        func append(_ value: String?) {
            if let value, URL(string: value) != nil { urls.insert(value) }
        }
        durl?.forEach {
            append($0.url)
            $0.backupURL?.forEach(append)
        }
        dash?.video?.forEach {
            append($0.baseURL)
            $0.backupURL?.forEach(append)
        }
        dash?.audio?.forEach {
            append($0.baseURL)
            $0.backupURL?.forEach(append)
        }
        return urls
    }
}

nonisolated enum PlayURLMediaExpiration {
    static let safetyMargin: TimeInterval = 90
    static let minimumReusableLifetime: TimeInterval = 15
    static func expirationDate(for data: PlayURLData, storedAt: Date, fallbackTTL: TimeInterval) -> Date {
        let fallbackExpiration = storedAt.addingTimeInterval(fallbackTTL)
        guard let mediaExpiration = earliestMediaURLExpirationDate(in: data) else { return fallbackExpiration }
        return min(fallbackExpiration, mediaExpiration.addingTimeInterval(-safetyMargin))
    }
    static func usesMediaURLExpiration(for data: PlayURLData) -> Bool {
        earliestMediaURLExpirationDate(in: data) != nil
    }
    static func isReusable(expirationDate: Date, now: Date = Date()) -> Bool {
        expirationDate.timeIntervalSince(now) > minimumReusableLifetime
    }
    private static func earliestMediaURLExpirationDate(in data: PlayURLData) -> Date? {
        var earliest: TimeInterval?
        for urlString in data.playbackMediaURLStrings {
            guard let ts = expirationTimestamp(in: urlString) else { continue }
            if let current = earliest {
                if ts < current { earliest = ts }
            } else {
                earliest = ts
            }
        }
        return earliest.map(Date.init(timeIntervalSince1970:))
    }
    static func expirationTimestamp(in urlString: String) -> TimeInterval? {
        guard let qIndex = urlString.firstIndex(of: "?") else { return nil }
        let queryStart = urlString.index(after: qIndex)
        let queryEnd = urlString[queryStart...].firstIndex(of: "#") ?? urlString.endIndex
        let query = urlString[queryStart..<queryEnd]
        var cursor = query.startIndex
        while cursor < query.endIndex {
            let nextAmp = query[cursor...].firstIndex(of: "&") ?? query.endIndex
            let pair = query[cursor..<nextAmp]
            if let eq = pair.firstIndex(of: "=") {
                let rawKey = pair[..<eq]
                let allowsHex: Bool
                let isMatch: Bool
                if asciiEqualsLowercase(rawKey, "deadline") || asciiEqualsLowercase(rawKey, "expires")
                    || asciiEqualsLowercase(rawKey, "expire") || asciiEqualsLowercase(rawKey, "expiration")
                    || asciiEqualsLowercase(rawKey, "e")
                {
                    isMatch = true
                    allowsHex = false
                } else if asciiEqualsLowercase(rawKey, "wstime") {
                    isMatch = true
                    allowsHex = true
                } else if asciiEqualsLowercase(rawKey, "hdnts") {
                    let value = pair[pair.index(after: eq)...]
                    if let ts = hdntsExpirationTimestamp(from: value) { return ts }
                    isMatch = false
                    allowsHex = false
                } else {
                    isMatch = false
                    allowsHex = false
                }
                if isMatch {
                    let value = pair[pair.index(after: eq)...]
                    if let ts = timestamp(from: value, allowsHex: allowsHex) { return ts }
                }
            }
            cursor = nextAmp < query.endIndex ? query.index(after: nextAmp) : query.endIndex
        }
        return nil
    }
    @inline(__always) private static func asciiEqualsLowercase(_ lhs: Substring, _ target: StaticString) -> Bool {
        let utf8 = lhs.utf8
        guard utf8.count == target.utf8CodeUnitCount else { return false }
        var idx = utf8.startIndex
        return target.withUTF8Buffer { targetBytes in
            for t in targetBytes {
                var b = utf8[idx]
                if b >= 0x41 && b <= 0x5A { b &+= 32 }
                if b != t { return false }
                utf8.formIndex(after: &idx)
            }
            return true
        }
    }
    private static func timestamp(from rawValue: Substring, allowsHex: Bool) -> TimeInterval? {
        var s = rawValue.startIndex
        var e = rawValue.endIndex
        while s < e && (rawValue[s] == " " || rawValue[s] == "\t") { s = rawValue.index(after: s) }
        while e > s {
            let p = rawValue.index(before: e)
            if rawValue[p] == " " || rawValue[p] == "\t" { e = p } else { break }
        }
        guard s < e else { return nil }
        let trimmed = rawValue[s..<e]
        guard let intVal = (allowsHex ? Int64(trimmed, radix: 16) : nil) ?? Int64(trimmed) else { return nil }
        let seconds = intVal > 10_000_000_000 ? TimeInterval(intVal) / 1000 : TimeInterval(intVal)
        return (seconds > 1_500_000_000 && seconds < 4_102_444_800) ? seconds : nil
    }
    private static func hdntsExpirationTimestamp(from rawValue: Substring) -> TimeInterval? {
        let decoded = String(rawValue).removingPercentEncoding ?? String(rawValue)
        for token in decoded.split(separator: "~") {
            guard token.count > 4 else { continue }
            let prefix = token.prefix(4)
            if asciiEqualsLowercase(prefix, "exp=") {
                if let ts = timestamp(from: token.dropFirst(4), allowsHex: false) {
                    return ts
                }
            }
        }
        return nil
    }
}


/// Small admission policy shared by ordinary card speculation on iOS and macOS.
nonisolated enum StartupSpeculationPolicy {
    static let readyTTL: TimeInterval = 90
    static let maximumPendingAge: TimeInterval = 2
    static let pressureCooldown: TimeInterval = 30
    static let pressedPriorityHold: TimeInterval = 2
    static func allowsMetadata(wifi: Bool, lowPower: Bool, thermal: Bool, focusedOther: Bool,
        pressureUntil: Date?, lowDataMode: Bool = false, now: Date = Date()) -> Bool {
        wifi && !lowPower && !thermal && !lowDataMode && !focusedOther && (pressureUntil.map { $0 <= now } ?? true)
    }
    static func mayReplace(currentIsPressed: Bool, nextIsPressed: Bool, currentAge: TimeInterval) -> Bool {
        !currentIsPressed || nextIsPressed || currentAge >= pressedPriorityHold
    }
    static func mayJoinPending(age: TimeInterval) -> Bool { age >= 0 && age <= maximumPendingAge }
}

// The former mobile-only codec negotiation is shared unchanged.
nonisolated enum PlayURLCodecPreference: String, CaseIterable {
    case av1, hevc, automatic, avc
    static func primaryPlaybackOrder(requestedQuality: Int?) -> [PlayURLCodecPreference] {
        playbackOrder(for: VideoCodecPreference.stored(), requestedQuality: requestedQuality)
    }
    static func extendedPlaybackOrder(requestedQuality: Int?) -> [PlayURLCodecPreference] {
        playbackOrder(for: VideoCodecPreference.stored(), requestedQuality: requestedQuality)
    }
    static func playbackOrder(for preference: VideoCodecPreference, requestedQuality: Int?)
        -> [PlayURLCodecPreference] {
        if requestedQuality.map({ SharedPlayURLCodecPolicy.requiresAutomaticCodecNegotiation(requestedQuality: $0) }) == true {
            return [.automatic]
        }
        let configuredOrder = preference.codecOrder.compactMap { codec -> PlayURLCodecPreference? in
            switch codec {
            case .av1: .av1
            case .hevc: .hevc
            case .h264: .avc
            case .unknown: nil
            }
        }
        guard configuredOrder.count > 1 else { return configuredOrder.isEmpty ? [.automatic] : configuredOrder }
        return configuredOrder.first == .av1 ? [.automatic] + configuredOrder : configuredOrder + [.automatic]
    }
    func videoCodecid(requestedQuality: Int) -> String? {
        guard !SharedPlayURLCodecPolicy.requiresAutomaticCodecNegotiation(requestedQuality: requestedQuality) else { return nil }
        switch self {
        case .av1: return "13"
        case .hevc: return "12"
        case .automatic: return nil
        case .avc: return "7"
        }
    }
    var stageSuffix: String {
        switch self {
        case .av1: "AV1"
        case .hevc: ""
        case .automatic: "AutoCodec"
        case .avc: "AVC"
        }
    }
    func accepts(_ data: PlayURLData) -> Bool {
        switch self {
        case .av1: data.dash?.video?.contains(where: \.isAV1VideoCodec) == true
        case .hevc: data.dash?.video?.contains(where: \.isHEVCVideoCodec) == true
        case .avc: data.dash?.video?.contains(where: \.isAVCVideoCodec) == true
        case .automatic: true
        }
    }
    var selectionCodecFamily: VideoCodecFamily? {
        switch self {
        case .av1: .av1
        case .hevc: .hevc
        case .avc: .h264
        case .automatic: VideoCodecPreference.stored().codecOrder.first
        }
    }
    var allowsUnavailableQualityFallback: Bool { self != .automatic }
}


nonisolated struct SharedPlayURLTargetUnavailableError: LocalizedError, Sendable {
    let requestedQuality: Int
    let fallbackQuality: Int?
    let fallbackData: PlayURLData?
    init(requestedQuality: Int, fallbackQuality: Int?, fallbackData: PlayURLData? = nil) {
        self.requestedQuality = requestedQuality
        self.fallbackQuality = fallbackQuality
        self.fallbackData = fallbackData
    }
    var errorDescription: String? { "目标清晰度 \(requestedQuality) 明确不可用" }
}

nonisolated struct PiliPlusWBIQualityAttempt: Sendable {
    let queryQuality: Int
    let selectedQuality: Int?
    let data: PlayURLData?
    let elapsedMilliseconds: Double
    let selectionElapsedMilliseconds: Double?
    let responseDiagnostic: String?
    let error: Error?
    // Response-local projection retained only for that selected attempt's
    // diagnostic formatter; never reused for later routing/quality decisions.
    var diagnosticProjection:PlayURLData.CanonicalVariantProjection?=nil
    var isSuccessful: Bool { error == nil && data != nil && selectedQuality != nil }
}

/// Shared bounded V18 target-first WBI transaction. Both platforms supply the
/// existing credential-owned transport and diagnostic adapter; no task races here.
nonisolated enum SharedPiliPlusWBIStartupPolicy {
    struct Outcome:Sendable {
        let initial:PiliPlusWBIQualityAttempt
        let rescue:PiliPlusWBIQualityAttempt?
        var selected:PiliPlusWBIQualityAttempt {
            if let rescue,rescue.isSuccessful {return rescue}
            return initial
        }
        var finalError:Error { rescue?.error ?? initial.error ?? BiliAPIError.emptyPlayURL }
    }
    static func primaryProbeQuality(requestedQuality:Int)->Int {
        requestedQuality == 116 ? 112 : requestedQuality
    }
    static func compatibilityRescueQuality(requestedQuality:Int,baseQuality:Int)->Int? {
        (requestedQuality > 80 && baseQuality > 80) ? 80 : nil
    }
    static func shouldRescue(after error:Error)->Bool {
        if error is SharedPlayURLTargetUnavailableError { return true }
        if case .emptyPlayURL = error as? BiliAPIError { return true }
        return false
    }
    static func run(requestedQuality:Int,keys:WBIKeys,
        request:@Sendable (Int,WBIKeys) async -> PiliPlusWBIQualityAttempt,
        refreshKeys:@Sendable () async throws -> WBIKeys,
        onStage:@Sendable (String) -> Void = {_ in}) async throws -> Outcome {
        try Task.checkCancellation()
        let primary=primaryProbeQuality(requestedQuality:requestedQuality)
        var activeKeys=keys
        onStage("baseRequest")
        var initial=await request(primary,activeKeys)
        if !initial.isSuccessful,let error=initial.error,SharedWBIRefreshPolicy.isRiskControlError(error) {
            try Task.checkCancellation()
            onStage("riskControlRefreshKeys")
            activeKeys=try await refreshKeys()
            try Task.checkCancellation()
            onStage("baseRetryAfter352")
            initial=await request(primary,activeKeys)
        }
        var rescue:PiliPlusWBIQualityAttempt?
        if !initial.isSuccessful,let error=initial.error,shouldRescue(after:error),
           let quality=compatibilityRescueQuality(requestedQuality:requestedQuality,baseQuality:primary) {
            try Task.checkCancellation()
            onStage("rescueRequest")
            rescue=await request(quality,activeKeys)
        }
        return Outcome(initial:initial,rescue:rescue)
    }
}

nonisolated enum SharedPlayURLCodecPolicy {
    static func preferredPlayURLCandidate(
        _ lhs: PlayURLData?, _ rhs: PlayURLData, requestedQuality: Int,
        rhsProjection: PlayURLData.CanonicalVariantProjection? = nil
    ) -> PlayURLData {
        guard let lhs else { return rhs }
        let lhsProjection = lhs.canonicalVariantProjection()
        let resolvedRhsProjection = rhsProjection ?? rhs.canonicalVariantProjection()
        let lhsMatches = lhsProjection.hasPlayableMediaQuality(requestedQuality)
        let rhsMatches = resolvedRhsProjection.hasPlayableMediaQuality(requestedQuality)
        if lhsMatches != rhsMatches { return rhsMatches ? rhs : lhs }
        guard let rhsQuality = resolvedRhsProjection.startupCandidateQuality(requestedQuality: requestedQuality) else {
            return lhs
        }
        guard let lhsQuality = lhsProjection.startupCandidateQuality(requestedQuality: requestedQuality) else {
            return rhs
        }
        return rhsQuality > lhsQuality ? rhs : lhs
    }

    static func canUseUnavailablePreferredStartupFallback(
        _ data: PlayURLData, requestedQuality: Int, isAuthoritativeSource: Bool) -> Bool {
        data.canonicalVariantProjection().canUseUnavailablePreferredStartupFallback(
            requestedQuality: requestedQuality, isAuthoritativeSource: isAuthoritativeSource)
    }
    static func canUsePiliPlusCompatibilityResponse(_ data: PlayURLData, requestedQuality: Int) -> Bool {
        data.canonicalVariantProjection().canUsePiliPlusCompatibilityResponse(requestedQuality: requestedQuality)
    }
    /// Preserve the existing response validation; this neither requests nor rewrites media.
    static func requirePlayablePayload(_ data:PlayURLData,required:Bool=true)throws->PlayURLData {
        if let code=data.code,code != 0 {throw BiliAPIError.api(code:code,message:data.message)}
        if required,data.playVariants.isEmpty {
            if data.hasAnyPlayURLPayload {
                throw BiliAPIError.unsupportedHardwarePlayback(
                    "播放接口已返回地址，但没有可用的 HEVC/AAC 硬解组合（\(data.rawPlayURLSummary)）")
            }
            throw BiliAPIError.emptyPlayURL
        }
        return data
    }
    static func requirePlayablePayload(
        _ data: PlayURLData,
        projection: PlayURLData.CanonicalVariantProjection,
        required: Bool = true
    ) throws -> PlayURLData {
        if let code = data.code, code != 0 { throw BiliAPIError.api(code: code, message: data.message) }
        if required, projection.isEmpty {
            if data.hasAnyPlayURLPayload {
                throw BiliAPIError.unsupportedHardwarePlayback(
                    "播放接口已返回地址，但没有可用的 HEVC/AAC 硬解组合（\(data.rawPlayURLSummary)）")
            }
            throw BiliAPIError.emptyPlayURL
        }
        return data
    }
    /// One response-local variant projection for the existing shared WBI
    /// validation and selection transaction. Each platform passes its existing
    /// policy snapshot; no cache, route state or media authority is retained.
    struct PreparedPiliPlusResponse:Sendable {
        let data:PlayURLData
        let projection:PlayURLData.CanonicalVariantProjection
        let selectedQuality:Int?
    }
    static func preparePiliPlusResponse(_ data:PlayURLData,
        policy:PlayURLData.CanonicalVariantProjection.Policy,requestedQuality:Int,
        buildVariants:((PlayURLData,PlayURLData.CanonicalVariantProjection.Policy)->[PlayVariant])?=nil)
        throws -> PreparedPiliPlusResponse {
        // Service denial stays terminal before building a projection.
        if let code=data.code,code != 0 {throw BiliAPIError.api(code:code,message:data.message)}
        let projection=data.canonicalVariantProjection(policy:policy,buildVariants:buildVariants)
        let playable=try requirePlayablePayload(data,projection:projection)
        return .init(data:playable,projection:projection,
            selectedQuality:projection.startupCandidateQuality(requestedQuality:requestedQuality))
    }
    /// CID proof is minted only from the caller's actual signed CID request.
    static func validatedPiliPlusResponse(_ data:PlayURLData,selectedQuality:Int?,requestedQuality:Int,
        bvid:String,cid:Int)throws->(data:PlayURLData,quality:Int){
        let selected=selectedQuality
        guard let selected,canUsePiliPlusCompatibilityResponse(data,requestedQuality:requestedQuality) else{
            throw SharedPlayURLTargetUnavailableError(requestedQuality:requestedQuality,fallbackQuality:selected,fallbackData:data)
        }
        var bound=data
        bound.startupCIDBoundIdentity = .init(bvid:bvid,cid:cid)
        return (bound,selected)
    }
    static func validatedPiliPlusResponse(
        _ data: PlayURLData,
        projection: PlayURLData.CanonicalVariantProjection,
        selectedQuality: Int?,
        requestedQuality: Int,
        bvid: String,
        cid: Int
    ) throws -> (data: PlayURLData, quality: Int) {
        let selected = selectedQuality
        guard let selected, projection.canUsePiliPlusCompatibilityResponse(requestedQuality: requestedQuality) else {
            throw SharedPlayURLTargetUnavailableError(requestedQuality: requestedQuality, fallbackQuality: selected, fallbackData: data)
        }
        var bound = data
        bound.startupCIDBoundIdentity = .init(bvid: bvid, cid: cid)
        return (bound, selected)
    }

    static func hasPlayableAdvertisedHFRFallback(in data: PlayURLData, quality: Int,
        codecFamily: VideoCodecFamily? = nil) -> Bool {
        guard quality == 116 || quality == 74 else { return false }
        func isRemoteURL(_ url: URL?) -> Bool {
            guard let url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
                return false
            }
            return url.host?.isEmpty == false
        }
        return data.playVariants.contains { variant in
            guard variant.quality == quality, variant.isHardwareDecodingCompatible, isRemoteURL(variant.videoURL),
                let video = variant.videoStream, video.id == quality,
                variant.audioStream != nil, isRemoteURL(variant.audioURL)
            else { return false }
            return codecFamily == nil || video.videoCodecFamily == codecFamily
        }
    }
    static func preferredStartupCandidate(_ lhs: PlayURLData?, _ rhs: PlayURLData, requestedQuality: Int)
        -> PlayURLData? {
        guard let rhsQuality = Self.startupCandidateQuality(in: rhs, requestedQuality: requestedQuality) else {
            return lhs
        }
        guard let lhs, let lhsQuality = Self.startupCandidateQuality(in: lhs, requestedQuality: requestedQuality) else {
            return rhs
        }
        return rhsQuality > lhsQuality ? rhs : lhs
    }
    static func requireRequestedQualityIfNeeded(_ data: PlayURLData, requestedQuality: Int) throws -> PlayURLData {
        guard Self.requiresAutomaticCodecNegotiation(requestedQuality: requestedQuality),
            !data.hasMediaPayloadQuality(requestedQuality)
        else { return data }
        throw BiliAPIError.emptyPlayURL
    }
    static func requireRequestedQualityIfNeeded(
        _ data: PlayURLData,
        projection: PlayURLData.CanonicalVariantProjection,
        requestedQuality: Int
    ) throws -> PlayURLData {
        guard Self.requiresAutomaticCodecNegotiation(requestedQuality: requestedQuality),
              !projection.hasMediaPayloadQuality(requestedQuality)
        else { return data }
        throw BiliAPIError.emptyPlayURL
    }
    static func shouldTryAlternatePlayURLCodec(after error: Error) -> Bool {
        guard let biliError = error as? BiliAPIError else { return false }
        switch biliError {
        case .emptyPlayURL, .unsupportedHardwarePlayback: return true
        default: return false
        }
    }
    static func hasPlayableDASHMedia(in data: PlayURLData, quality: Int, codecFamily: VideoCodecFamily)
        -> Bool {
        guard data.dash?.bestAudioStream?.playURL(cdnPreference: .automatic) != nil else { return false }
        return (data.dash?.video ?? []).contains { stream in
            guard stream.id == quality, stream.videoCodecFamily == codecFamily,
                stream.isHardwareDecodingCompatibleVideo, stream.playURL(cdnPreference: .automatic) != nil
            else { return false }
            guard [116, 74].contains(quality) else { return true }
            return DASHStream.numericFrameRate(from: stream.frameRate).map { $0 >= 50 } ?? false
        }
    }
    static func requiresAutomaticCodecNegotiation(requestedQuality: Int) -> Bool {
        [125, 126, 129].contains(requestedQuality)
    }
    static func shouldContinueCodecFallback(
        for data: PlayURLData, requestedQuality: Int, requestedCodecFamily: VideoCodecFamily? = nil,
        allowsUnavailableQualityFallback: Bool = false) -> Bool {
        let projection = data.canonicalVariantProjection()
        if projection.hasPlayableMediaQuality(requestedQuality) {
            guard let requestedCodecFamily else { return false }
            return !hasPlayableDASHMedia(in: data, quality: requestedQuality, codecFamily: requestedCodecFamily)
        }
        guard allowsUnavailableQualityFallback, let requestedCodecFamily,
            projection.hasExplicitlyUnavailableQuality(requestedQuality),
            let fallbackQuality = BiliVideoQuality.supportedQualities.first(where: {
                $0 < requestedQuality && projection.advertisedQualities.contains($0)
            })
        else { return true }
        return !hasPlayableDASHMedia(in: data, quality: fallbackQuality, codecFamily: requestedCodecFamily)
            && !projection.hasPlayableAdvertisedHFRFallback(quality: fallbackQuality, codecFamily: requestedCodecFamily)
    }
    static func startupCandidateQuality(in data: PlayURLData, requestedQuality: Int) -> Int? {
        data.playVariants.filter { variant in
            variant.isPlayable && variant.quality <= requestedQuality
                && (variant.quality < requestedQuality || variant.satisfiesPreferredQuality(requestedQuality))
        }.map(\.quality).max()
    }
}

/// Exact existing PGC API request shapes, shared by both native adapters. The
/// server's signed response remains authoritative for region/entitlement.
nonisolated enum BiliSharedPGCRequest {
    static let seasonPath="/pgc/view/web/season"
    static let playURLPath="/pgc/player/web/v2/playurl"
    static let webUserAgent=BiliSharedPlayURLQuery.webUserAgent
    static func referer(seasonID:Int?,epID:Int?)->String {
        epID.map{"https://www.bilibili.com/bangumi/play/ep\($0)"}
        ?? seasonID.map{"https://www.bilibili.com/bangumi/play/ss\($0)"}
        ?? "https://www.bilibili.com/bangumi/play/"
    }
    static func seasonCandidates(seasonID:Int?,epID:Int?)->[(query:[String:String],referer:String)] {
        var result=[(query:[String:String],referer:String)]()
        if let epID,epID>0{result.append((["ep_id":String(epID)],referer(seasonID:nil,epID:epID)))}
        if let seasonID,seasonID>0{result.append((["season_id":String(seasonID)],referer(seasonID:seasonID,epID:nil)))}
        return result
    }
    static func playQuery(bvid:String,cid:Int,seasonID:Int?,epID:Int?,requestedQuality:Int,platform:String,codec:PlayURLCodecPreference)->[String:String] {
        var query=["cid":String(cid),"qn":String(requestedQuality),"fnval":"4048","fnver":"0",
            "fourk":"1","platform":platform,"high_quality":"1","otype":"json","try_look":"1",
            "gaia_source":"pre-load","isGaiaAvoided":"true","web_location":"1315873"]
        if bvid.hasPrefix("BV"){query["bvid"]=bvid}
        if let seasonID{query["season_id"]=String(seasonID)}
        if let epID{query["ep_id"]=String(epID)}
        if let code=codec.videoCodecid(requestedQuality:requestedQuality){query["video_codecid"]=code}
        return query
    }
    /// No alternate API, anonymous retry or entitlement reinterpretation.
    static func responseData(_ result:PgcPlayURLResult?)throws->PlayURLData {
        guard let data=result?.videoInfo else{throw BiliAPIError.missingPayload}
        if let code=data.code,code != 0{throw BiliAPIError.api(code:code,message:data.message)}
        return data
    }
    static func validatedData(_ result:PgcPlayURLResult?,codec:PlayURLCodecPreference,requestedQuality:Int)throws->PlayURLData {
        let data=try responseData(result)
        let projection=data.canonicalVariantProjection()
        if projection.isEmpty {
            if data.hasAnyPlayURLPayload{throw BiliAPIError.unsupportedHardwarePlayback(
                "番剧播放接口已返回地址，但没有可用的 HEVC/AAC 硬解组合（\(data.rawPlayURLSummary)）")}
            throw BiliAPIError.emptyPlayURL
        }
        if SharedPlayURLCodecPolicy.requiresAutomaticCodecNegotiation(requestedQuality:requestedQuality),
           !projection.hasMediaPayloadQuality(requestedQuality) {
            throw BiliAPIError.emptyPlayURL
        }
        guard codec.accepts(data) else{throw BiliAPIError.emptyPlayURL}
        return data
    }
}

/// Bounded exact-target first-segment prefetch budget shared across iOS and macOS.
/// Wi-Fi allows bounded video+audio first-segment prefetch; cellular uses a smaller
/// byte budget and stricter dwell; low power, thermal pressure, low data mode, memory
/// pressure, or active playback bandwidth scarcity force immediate backoff.
nonisolated enum StartupMediaPrefetchBudgetPolicy {
    enum NetworkTier: String, Sendable, Equatable {
        case wifi, cellular, constrained, unknown
    }
    struct Decision: Sendable, Equatable {
        let allowsMetadata: Bool
        let allowsFirstSegmentPrefetch: Bool
        let maxConcurrentPrefetches: Int
        let videoFirstSegmentByteBudget: Int
        let audioFirstSegmentByteBudget: Int
        let minimumVisibleDwellSeconds: TimeInterval
        let backoffReason: String?

        static func disabled(reason: String) -> Decision {
            Decision(
                allowsMetadata: false,
                allowsFirstSegmentPrefetch: false,
                maxConcurrentPrefetches: 0,
                videoFirstSegmentByteBudget: 0,
                audioFirstSegmentByteBudget: 0,
                minimumVisibleDwellSeconds: 0,
                backoffReason: reason)
        }
    }

    static let defaultWiFiVideoFirstSegmentBytes = 512 * 1024
    static let defaultWiFiAudioFirstSegmentBytes = 128 * 1024
    static let defaultCellularVideoFirstSegmentBytes = 128 * 1024
    static let defaultCellularAudioFirstSegmentBytes = 64 * 1024

    static func evaluate(
        network: NetworkTier,
        isLowPowerModeEnabled: Bool,
        isThermallyElevated: Bool,
        isLowDataModeEnabled: Bool,
        isActivePlaybackBandwidthConstrained: Bool,
        isFocusedOtherPlayback: Bool,
        pressureUntil: Date?,
        wifiVideoBytes: Int = defaultWiFiVideoFirstSegmentBytes,
        wifiAudioBytes: Int = defaultWiFiAudioFirstSegmentBytes,
        cellularVideoBytes: Int = defaultCellularVideoFirstSegmentBytes,
        cellularAudioBytes: Int = defaultCellularAudioFirstSegmentBytes,
        now: Date = Date()
    ) -> Decision {
        if isLowPowerModeEnabled { return .disabled(reason: "lowPower") }
        if isThermallyElevated { return .disabled(reason: "thermalPressure") }
        if isLowDataModeEnabled || network == .constrained { return .disabled(reason: "lowDataMode") }
        if isActivePlaybackBandwidthConstrained { return .disabled(reason: "activePlaybackBandwidth") }
        if isFocusedOtherPlayback { return .disabled(reason: "focusedOtherPlayback") }
        if let pressureUntil, pressureUntil > now { return .disabled(reason: "memoryPressure") }

        switch network {
        case .wifi:
            return Decision(
                allowsMetadata: true,
                allowsFirstSegmentPrefetch: true,
                maxConcurrentPrefetches: 1,
                videoFirstSegmentByteBudget: max(0, wifiVideoBytes),
                audioFirstSegmentByteBudget: max(0, wifiAudioBytes),
                minimumVisibleDwellSeconds: 0.45,
                backoffReason: nil)
        case .cellular:
            return Decision(
                allowsMetadata: true,
                allowsFirstSegmentPrefetch: true,
                maxConcurrentPrefetches: 1,
                videoFirstSegmentByteBudget: max(0, cellularVideoBytes),
                audioFirstSegmentByteBudget: max(0, cellularAudioBytes),
                minimumVisibleDwellSeconds: 0.85,
                backoffReason: nil)
        case .constrained:
            return .disabled(reason: "lowDataMode")
        case .unknown:
            return .disabled(reason: "unknownNetwork")
        }
    }
}

/// One ordered codec negotiation loop for WBI and legacy requests. Transport
/// adapters keep validation/caching, keys and credential ownership; this owns
/// all quality/codec retry and best-candidate decisions.
nonisolated enum SharedPlayURLCodecFallbackTransaction {
    struct WBIState:Sendable{
        var keys:WBIKeys
        var didRefreshRiskControl=false
    }
    static func run<State:Sendable>(requestedQuality:Int,codecPreference:VideoCodecPreference,
        ordered:[PlayURLCodecPreference],initialState:State,allowsCodecFallbackAfterAnyError:Bool=false,
        terminalErrorsStayTerminal:Bool=false,
        request:@Sendable (PlayURLCodecPreference,State) async throws->(PlayURLData,State)) async throws->PlayURLData {
        var state=initialState
        var lastError:Error?,best:PlayURLData?
        for codec in ordered{
            try Task.checkCancellation()
            do{
                let (data,next)=try await request(codec,state)
                state=next
                try Task.checkCancellation()
                let family=codec == .automatic ? codecPreference.codecOrder.first:codec.selectionCodecFamily
                if SharedPlayURLCodecPolicy.shouldContinueCodecFallback(for:data,requestedQuality:requestedQuality,
                    requestedCodecFamily:family,allowsUnavailableQualityFallback:codec.allowsUnavailableQualityFallback){
                    best=SharedPlayURLCodecPolicy.preferredStartupCandidate(best,data,requestedQuality:requestedQuality)
                    continue
                }
                return data
            }catch{
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled{throw CancellationError()}
                lastError=error
                if let denial = SharedFullPlayURLFallbackTransaction.serviceDenial(error) {
                    // Preserve a playable candidate without hiding the terminal
                    // denial from the enclosing transaction. Desktop callers opt out.
                    if !terminalErrorsStayTerminal, let best {
                        throw SharedFullPlayURLFallbackTransaction.ServiceDeniedWithCandidate(denial: denial, candidate: best)
                    }
                    throw denial
                }
                guard allowsCodecFallbackAfterAnyError || SharedPlayURLCodecPolicy.shouldTryAlternatePlayURLCodec(after:error) else{
                    if terminalErrorsStayTerminal{throw error}
                    break
                }
            }
        }
        if let best{return best}
        throw lastError ?? BiliAPIError.emptyPlayURL
    }
}
/// Canonical existing full fallback stage order. The desktop's authenticated-only
/// admission deliberately excludes legacy cross-credential DASH merges and
/// extra webpage GET; the established mobile path keeps its original stages.
nonisolated enum SharedFullPlayURLFallbackTransaction {
    /// Internal terminal outcome: the candidate is from this very transaction,
    /// not a fresh request, account switch, or proof of target unavailability.
    struct ServiceDeniedWithCandidate: LocalizedError, Sendable {
        let denial: BiliAPIError
        let candidate: PlayURLData
        var errorDescription: String? { denial.localizedDescription }
    }
    /// A final service rejection isn't a missing manifest or a codec miss.
    static func serviceDenial(_ error: Error) -> BiliAPIError? {
        let api = (error as? ServiceDeniedWithCandidate)?.denial ?? (error as? BiliAPIError)
        guard let api, case .api(let code, _) = api, code == -351 || code == -352 else { return nil }
        return api
    }
    enum Stage:String,Sendable,CaseIterable {
        case configuredWBI="wbiPrimary",webWBI="wbiWebQualityProbe",configuredLegacy="legacyPrimary"
        case anonymousMetadata,anonymousLegacy="legacyAnonymousFallback",webpage="webpagePlayInfo"
        var usesAuthenticatedCookie:Bool {
            self != .anonymousMetadata && self != .anonymousLegacy
        }
        func source(configured:PlaybackStreamSourcePreference)->PlaybackStreamSourcePreference{
            self == .webWBI ? .web:configured
        }
    }
    enum Admission:Sendable { case establishedMobile,authenticatedOnly }
    enum Disposition:Sendable{case target,qualityMiss,observed,webpage,webpageMerged,failed,bestFallback}
    struct Feedback:Sendable{
        let stage:Stage
        let disposition:Disposition
        let data:PlayURLData?
        let error:Error?
    }
    static func stages(source:PlaybackStreamSourcePreference,admission:Admission)->[Stage]{
        var ordered:[Stage]=[.configuredWBI]
        if source != .web{ordered.append(.webWBI)}
        ordered.append(.configuredLegacy)
        if case .establishedMobile=admission{ordered += [.anonymousMetadata,.anonymousLegacy,.webpage]}
        return ordered
    }
    /// Mac only continues on typed compatibility or locally unavailable page
    /// authority. Risk/auth/region/rate/TLS/transport/cancellation/unknown
    /// failures never trigger another full fallback request.
    static func permitsAuthenticatedContinuation(after error:Error)->Bool{
        if error is SharedStartupWebpageIdentityUnavailableError{return true}
        return SharedPiliPlusWBIStartupPolicy.shouldRescue(after:error)
            || SharedPlayURLCodecPolicy.shouldTryAlternatePlayURLCodec(after:error)
    }
    /// A completed scoped candidate can survive an ordinary transport failure of the
    /// optional route. No new request, authentication change, or security exception.
    static func permitsRetainingAuthenticatedCandidate(after error:Error)->Bool {
        guard let urlError=error as? URLError else{return false}
        switch urlError.code {
        case .timedOut,.cannotFindHost,.dnsLookupFailed,.cannotConnectToHost,.networkConnectionLost,.notConnectedToInternet:
            return true
        default:return false
        }
    }
    static func run(source:PlaybackStreamSourcePreference,requestedQuality:Int,admission:Admission,
        initialBest:PlayURLData?=nil,preservesServiceDenialWithCandidate:Bool=false,request:@Sendable (Stage) async throws->PlayURLData,
        onFeedback:@Sendable (Feedback)->Void={_ in}) async throws->PlayURLData{
        var best=initialBest,lastError:Error?
        for stage in stages(source:source,admission:admission){
            try Task.checkCancellation()
            do{
                let data=try await request(stage)
                try Task.checkCancellation()
                switch stage{
                case .configuredWBI,.webWBI,.configuredLegacy:
                    let projection=data.canonicalVariantProjection()
                    if projection.hasPlayableMediaQuality(requestedQuality){
                        onFeedback(.init(stage:stage,disposition:.target,data:data,error:nil))
                        return stage == .configuredWBI ? data:data.withoutAudioRecoveryLaneOrigin()
                    }
                    best=SharedPlayURLCodecPolicy.preferredPlayURLCandidate(best,data,requestedQuality:requestedQuality,rhsProjection:projection)
                    onFeedback(.init(stage:stage,disposition:.qualityMiss,data:data,error:nil))
                case .anonymousMetadata:
                    if !data.playVariants.isEmpty{
                        let merged=best?.mergingPlayableStreams(from:data) ?? data
                        if merged.highestPlayableQuality >= (best?.highestPlayableQuality ?? 0){best=merged}
                    }
                    onFeedback(.init(stage:stage,disposition:.observed,data:data,error:nil))
                case .anonymousLegacy:
                    if let existing=best{
                        let merged=existing.mergingPlayableStreams(from:data)
                        if merged.highestPlayableQuality>existing.highestPlayableQuality || data.durl?.isEmpty==false{best=merged}
                    }else if data.highestPlayableQuality>0{best=data}
                    onFeedback(.init(stage:stage,disposition:.observed,data:data,error:nil))
                case .webpage:
                    if let best{
                        let merged=best.mergingPlayableStreams(from:data)
                        onFeedback(.init(stage:stage,disposition:.webpageMerged,data:merged,error:nil))
                        return merged
                    }
                    onFeedback(.init(stage:stage,disposition:.webpage,data:data,error:nil))
                    return data
                }
            }catch{
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled{throw CancellationError()}
                onFeedback(.init(stage:stage,disposition:.failed,data:nil,error:error))
                if let denial = serviceDenial(error) {
                    // Only an already obtained playable candidate can finish a mobile
                    // transaction. Never request another profile, codec or webpage.
                    if case .establishedMobile = admission {
                        if let held = error as? ServiceDeniedWithCandidate {
                            best = SharedPlayURLCodecPolicy.preferredStartupCandidate(best, held.candidate, requestedQuality: requestedQuality)
                        }
                        if let best, SharedPlayURLCodecPolicy.startupCandidateQuality(in: best, requestedQuality: requestedQuality) != nil {
                            onFeedback(.init(stage:stage,disposition:.bestFallback,data:best,error:denial))
                            let data = best.withoutAudioRecoveryLaneOrigin()
                            if preservesServiceDenialWithCandidate {throw ServiceDeniedWithCandidate(denial:denial,candidate:data)}
                            return data
                        }
                    }
                    throw denial
                }
                if case .authenticatedOnly=admission,!permitsAuthenticatedContinuation(after:error){throw error}
                // Existing mobile preserves the prior last error when its final
                // webpage request fails, unless it already has a usable fallback.
                if stage == .webpage{
                    if let best{
                        onFeedback(.init(stage:stage,disposition:.bestFallback,data:best,error:error))
                        return best.withoutAudioRecoveryLaneOrigin()
                    }
                    throw lastError ?? error
                }
                lastError=error
            }
        }
        if let best{return best.withoutAudioRecoveryLaneOrigin()}
        throw lastError ?? BiliAPIError.emptyPlayURL
    }
}
