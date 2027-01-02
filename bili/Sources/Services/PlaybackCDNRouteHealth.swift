import Foundation
import os
#if canImport(UIKit)
    import UIKit
#endif

private nonisolated final class PlaybackNetworkAddressFamilyPreferenceCache: @unchecked Sendable {
    static let shared = PlaybackNetworkAddressFamilyPreferenceCache()
    private static let storageKey = "cc.bili.playback.networkAddressFamilyPreference.v1"
    private struct CacheState {
        var version: UInt64 = 0
        var preference: PlaybackNetworkAddressFamilyPreference?
    }
    private let state = OSAllocatedUnfairLock(initialState: CacheState())
    func current() -> PlaybackNetworkAddressFamilyPreference {
        let version = BiliStandardUserDefaultsVersion.shared.current
        if let cached = state.withLock({ $0.version == version ? $0.preference : nil }) {
            return cached
        }
        let resolved =
            UserDefaults.standard.string(forKey: Self.storageKey)
            .flatMap(PlaybackNetworkAddressFamilyPreference.init(rawValue:)) ?? .automatic
        state.withLock {
            $0.version = version
            $0.preference = resolved
        }
        return resolved
    }
    func invalidate() {
        state.withLock { $0.preference = nil }
    }
}

nonisolated struct PlaybackCDNRouteHealthSample: Codable, Equatable, Sendable {
    let host: String
    let networkClass: String
    let recordedAt: Date
    let succeeded: Bool
    let isStartup: Bool
    let slowStartup: Bool
    let buffered: Bool
    let startupMilliseconds: Int?
    var nativeVideoLegToFirstObservedBodyMilliseconds: Int? = nil
}

nonisolated struct PlaybackCDNRouteHealthScope: Hashable, Sendable {
    let networkClass: String
    let protocolFamily: String
    let networkGeneration: UInt64

    init(networkClass: String, protocolFamily: String = "automatic", networkGeneration: UInt64 = 0) {
        self.networkClass = networkClass
        self.protocolFamily = protocolFamily
        self.networkGeneration = networkGeneration
    }

    static func current() -> PlaybackCDNRouteHealthScope {
        current(networkClass: PlaybackEnvironment.current.networkClass)
    }

    static func current(networkClass: PlaybackEnvironment.NetworkClass) -> PlaybackCDNRouteHealthScope {
        let family = PlaybackNetworkAddressFamilyPreferenceCache.shared.current()
        return PlaybackCDNRouteHealthScope(
            networkClass: networkClass.rawValue,
            protocolFamily: family.rawValue,
            networkGeneration: NetworkPathSnapshot.shared.networkGeneration)
    }

    static func invalidateAddressFamilyCache() {
        PlaybackNetworkAddressFamilyPreferenceCache.shared.invalidate()
    }

    static func forNetworkClass(_ networkClass: PlaybackEnvironment.NetworkClass) -> PlaybackCDNRouteHealthScope {
        current(networkClass: networkClass)
    }

    var key: String { "\(networkClass)|\(protocolFamily)|\(networkGeneration)" }
    var persistentKey: String { "\(networkClass)|\(protocolFamily)" }
    var isUnknown: Bool { networkClass == "unknown" }
    func isCurrent() -> Bool { self == Self.current() }

    static func persistentScopeKey(from rawScopeKey: String) -> String {
        let parts = rawScopeKey.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return rawScopeKey }
        return "\(parts[0])|\(parts[1])"
    }

    static func parsedGeneration(fromScopeKey rawScopeKey: String) -> UInt64 {
        let parts = rawScopeKey.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 3, let generation = UInt64(parts[2]) else { return 0 }
        return generation
    }
}

/// First-party API egress hint, not a physical-device or CDN POP location.
/// No cookies, account data, IP field, coordinate, city, or response logging.
/// This module is dormant until a future explicit non-startup caller enables
/// refresh. Playback reads the cache synchronously and never waits for a lookup.
nonisolated struct BiliFirstPartyZoneProfile:Equatable,Sendable {
    enum Operator:String,Sendable {
        case telecom="ct",unicom="cu",mobile="cm"
        init?(reported:String?) {
            switch reported?.trimmingCharacters(in:.whitespacesAndNewlines) {
            case "电信","中国电信":self = .telecom
            case "联通","中国联通":self = .unicom
            case "移动","中国移动":self = .mobile
            default:return nil
            }
        }
        func matchesDeclaredCarrier(_ label:String)->Bool {
            label==rawValue || (self == .mobile && label=="cmcc")
        }
    }
    let province:String?
    let operatorHint:Operator?
}

nonisolated final class BiliFirstPartyZoneLookup:@unchecked Sendable {
    enum Outcome:Equatable,Sendable {case success(BiliFirstPartyZoneProfile),unusable,transient,denied}
    private struct Envelope:Decodable {
        struct Zone:Decodable {
            let country:String?
            let countryCode:Int?
            let province:String?
            let isp:String?
            enum CodingKeys:String,CodingKey {case country,province,isp;case countryCode="country_code"}
        }
        let code:Int
        // Decode only the permitted fields. Denials may return null/array.
        let data:Zone?
        enum CodingKeys:String,CodingKey {case code,data}
        init(from decoder:Decoder)throws {
            let c=try decoder.container(keyedBy:CodingKeys.self)
            code=try c.decode(Int.self,forKey:.code)
            data=code==0 ? try c.decodeIfPresent(Zone.self,forKey:.data):nil
        }
    }
    static let maximumResponseBytes=8_192
    static let endpoint=URL(string:"https://api.bilibili.com/x/web-interface/zone")!
    static let shared=BiliFirstPartyZoneLookup()
    private static let successTTL:TimeInterval=30*60
    private static let failureTTL:TimeInterval=15*60
    private static let minimumStartGap:TimeInterval=60
    typealias ScopeProvider=@Sendable ()->PlaybackCDNRouteHealthScope?
    typealias Transport=@Sendable (PlaybackCDNRouteHealthScope)async->Outcome
    private struct Entry {
        let scope:PlaybackCDNRouteHealthScope
        let profile:BiliFirstPartyZoneProfile
        let expiresAt:TimeInterval
    }
    private struct Flight {
        let id:UUID
        let scope:PlaybackCDNRouteHealthScope
        var task:Task<Void,Never>?
    }
    private let lock=NSLock()
    private let scopeProvider:ScopeProvider
    private let clock:@Sendable ()->TimeInterval
    private let transport:Transport?
    private let automaticScopeAllowed:@Sendable(PlaybackCDNRouteHealthScope)->Bool
    private var automaticRuntimeEnabled:Bool
    private var automaticAttemptedScopes=Set<PlaybackCDNRouteHealthScope>()
    private var entry:Entry?
    private var flight:Flight?
    private var nextStartAt:TimeInterval=0
    private var deniedForProcess=false
    init(scopeProvider:@escaping ScopeProvider={BiliFirstPartyZoneLookup.currentScope()},
        clock:@escaping @Sendable ()->TimeInterval={ProcessInfo.processInfo.systemUptime},
        transport:Transport?=nil,automaticRuntimeEnabled:Bool=false,
        automaticScopeAllowed:@escaping @Sendable(PlaybackCDNRouteHealthScope)->Bool={BiliFirstPartyZoneLookup.currentAutomaticScopeAllowed($0)}) {
        self.scopeProvider=scopeProvider;self.clock=clock;self.transport=transport
        self.automaticRuntimeEnabled=automaticRuntimeEnabled;self.automaticScopeAllowed=automaticScopeAllowed
    }
    static func currentAutomaticScopeAllowed(_ scope:PlaybackCDNRouteHealthScope)->Bool {
        guard currentScope()==scope else{return false}
        let selection=SharedDeclaredPlaybackNetworkSelection.current(isCellularNetwork:scope.networkClass=="cellular")
        return selection.isAutomatic && selection.regionalPreference.isAutomatic
    }
    /// Normal platform UI calls this common entry. It sends no HTTP itself;
    /// unit-test hosts and diagnostic-only windows cannot enable live lookup.
    func enableAutomaticRuntimeIfNormalUI() {
        let environment=ProcessInfo.processInfo.environment
        guard environment["XCTestConfigurationFilePath"]==nil,environment["XCTestBundlePath"]==nil else{return}
        lock.withLock{automaticRuntimeEnabled=true}
    }
    /// Called only after decoding an actual clean signed regional candidate.
    /// Read a current profile synchronously; start at most one detached
    /// utility attempt per exact live path scope, with no startup await.
    func automaticProfileAndSchedule(scope:PlaybackCDNRouteHealthScope)->BiliFirstPartyZoneProfile? {
        guard lock.withLock({automaticRuntimeEnabled}),scopeProvider()==scope,
              automaticScopeAllowed(scope) else{return nil}
        if let profile=cachedProfile(scope:scope){return profile}
        _=admitRefresh(expectedScope:scope,automatic:true)
        return nil
    }
    static func currentScope()->PlaybackCDNRouteHealthScope? {
        guard NetworkPathSnapshot.shared.networkUnavailable==false,
              NetworkPathSnapshot.shared.diagnosticPathStatus=="satisfied" else{return nil}
        let scope=PlaybackCDNRouteHealthScope.current()
        return ["wifi","cellular"].contains(scope.networkClass) ? scope:nil
    }
    static func decode(_ data:Data)->Outcome {
        guard data.count<=maximumResponseBytes,
              let envelope=try? JSONDecoder().decode(Envelope.self,from:data) else{return .transient}
        guard envelope.code==0 else{return .denied}
        guard let zone=envelope.data,zone.country=="中国",
              zone.countryCode==nil || zone.countryCode==86 else{return .unusable}
        let province=zone.province.flatMap { raw -> String? in
            let value=raw.trimmingCharacters(in:.whitespacesAndNewlines)
            // Exact recognized public-data province name only. No guessed
            // aliases, numeric identifiers, punctuation, or raw API payload.
            guard !value.isEmpty,value.count<=16,
                  RegionalProvinceData.provinceCode(providerLabel:value) != nil else{return nil}
            return value
        }
        let carrier=BiliFirstPartyZoneProfile.Operator(reported:zone.isp)
        guard province != nil || carrier != nil else{return .unusable}
        return .success(.init(province:province,operatorHint:carrier))
    }
    /// One exact no-credential request, independent of account/API URLCache.
    static func request()->URLRequest {
        var request=URLRequest(url:endpoint,cachePolicy:.reloadIgnoringLocalAndRemoteCacheData,timeoutInterval:3)
        request.httpMethod="GET"
        request.httpShouldHandleCookies=false
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        return request
    }
    static func configuration()->URLSessionConfiguration {
        let c=URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.urlCache=nil;c.httpCookieStorage=nil;c.httpShouldSetCookies=false;c.urlCredentialStorage=nil
        c.httpAdditionalHeaders=[:]
        c.waitsForConnectivity=false;c.allowsConstrainedNetworkAccess=false
        c.timeoutIntervalForRequest=3;c.timeoutIntervalForResource=5;c.httpMaximumConnectionsPerHost=1
        return c
    }
    private static func fetch(scope:PlaybackCDNRouteHealthScope,authorization:@Sendable()->Bool={true})async->Outcome {
        guard !Task.isCancelled,currentScope()==scope,authorization() else{return .transient}
        let session=URLSession(configuration:configuration(),delegate:MacAPIRedirectFence(),delegateQueue:nil)
        // Cancel an unconsumed oversized/denied response rather than letting
        // URLSession drain the rest after this bounded lookup returns.
        defer{session.invalidateAndCancel()}
        do {
            guard !Task.isCancelled,currentScope()==scope,authorization() else{return .transient}
            let (bytes,response)=try await session.bytes(for:request())
            guard let http=response as? HTTPURLResponse,http.statusCode==200,http.url==endpoint else{return .denied}
            guard response.expectedContentLength<=Int64(maximumResponseBytes),currentScope()==scope,authorization()
            else{return .transient}
            var payload=Data()
            for try await byte in bytes {
                guard !Task.isCancelled,payload.count<maximumResponseBytes else{return .transient}
                if payload.count%256==0 {
                    guard currentScope()==scope,authorization() else{return .transient}
                }
                payload.append(byte)
            }
            guard !Task.isCancelled,currentScope()==scope,authorization() else{return .transient}
            return decode(payload)
        }catch{return .transient}
    }
    #if DEBUG
    /// Read-only lifecycle evidence, useful for deterministic offline tests.
    var refreshInFlight:Bool {lock.withLock{flight != nil}}
    var refreshDeniedForProcess:Bool {lock.withLock{deniedForProcess}}
    #endif
    /// No stale or untrusted old generation may be used as a geographic hint.
    func cachedProfile(scope:PlaybackCDNRouteHealthScope)->BiliFirstPartyZoneProfile? {
        guard scopeProvider()==scope else{return nil}
        let now=clock()
        return lock.withLock {
            guard !deniedForProcess,scopeProvider()==scope,let entry,entry.scope==scope,entry.expiresAt>now else{return nil}
            return entry.profile
        }
    }
    /// Starts at most one utility request globally; never an await on startup.
    /// A path change invalidates the old receipt and asks its task to cancel.
    /// The next caller may enter only after actual flight termination.
    @discardableResult func refreshIfNeeded()->Bool {
        admitRefresh(expectedScope:nil,automatic:false)
    }
    private func admitRefresh(expectedScope:PlaybackCDNRouteHealthScope?,automatic:Bool)->Bool {
        guard let scope=scopeProvider(),expectedScope.map({$0==scope}) != false else{return false}
        let now=clock()
        let reservation:(id:UUID?,cancel:Task<Void,Never>?)=lock.withLock {
            guard !deniedForProcess,scopeProvider()==scope else{return(nil,nil)}
            if automatic {
                guard automaticRuntimeEnabled,automaticScopeAllowed(scope),!automaticAttemptedScopes.contains(scope)
                else{return(nil,nil)}
            }
            if let flight{return(nil,flight.scope==scope ? nil:flight.task)}
            if let entry,entry.scope==scope,entry.expiresAt>now{return(nil,nil)}
            guard now>=nextStartAt else{return(nil,nil)}
            let id=UUID()
            flight=Flight(id:id,scope:scope,task:nil)
            if automatic {
                automaticAttemptedScopes=automaticAttemptedScopes.filter{$0.networkGeneration==scope.networkGeneration}
                automaticAttemptedScopes.insert(scope)
            }
            nextStartAt=now+Self.minimumStartGap
            return(id,nil)
        }
        reservation.cancel?.cancel()
        guard let id=reservation.id else{return false}
        let task=Task.detached(priority:.utility){[weak self] in
            guard let self else{return}
            let authorized:@Sendable()->Bool={self.scopeProvider()==scope && (!automatic || self.automaticScopeAllowed(scope))}
            guard !Task.isCancelled,authorized() else{
                self.finish(id:id,scope:scope,automatic:automatic,outcome:.transient);return
            }
            let outcome:Outcome
            if let transport=self.transport {outcome=await transport(scope)}
            else {outcome=await Self.fetch(scope:scope,authorization:authorized)}
            self.finish(id:id,scope:scope,automatic:automatic,
                outcome:Task.isCancelled && outcome != .denied ? .transient:outcome)
        }
        let stillOwned=lock.withLock {
            guard flight?.id==id else{return false}
            flight?.task=task;return true
        }
        if !stillOwned{task.cancel()}
        return true
    }
    private func finish(id:UUID,scope:PlaybackCDNRouteHealthScope,automatic:Bool,outcome:Outcome) {
        let now=clock()
        lock.withLock {
            guard flight?.id==id else{return}
            flight=nil
            switch outcome {
            case .denied:
                deniedForProcess=true;entry=nil
            case .success(let profile) where scopeProvider()==scope && (!automatic || automaticScopeAllowed(scope)):
                entry=Entry(scope:scope,profile:profile,expiresAt:now+Self.successTTL)
            case .success:
                // Stale response never publishes into the new epoch.
                break
            case .transient,.unusable:
                nextStartAt=max(nextStartAt,now+Self.failureTTL)
            }
        }
    }
}

nonisolated struct PlaybackCDNRouteHealthSummary: Equatable, Sendable {
    let host: String
    let trustedSamples: Int
    let recentFailures: Int
    let goodStartups: Int
    let slowStartups: Int
    let bufferingEvents: Int
    let recentBufferingEvents: Int
    let averageStartupMilliseconds: Int?
    let score: Double
    let isDegraded: Bool
    let isTrustedCandidate: Bool
    // Derived from the existing bounded sample ring; not persisted or scored separately.
    var totalFailures: Int? = nil
    var medianRecentNativeRangeBodyMilliseconds: Int? = nil
    var ewmaStartupMilliseconds: Int? = nil
    var historicalPriorStartupMilliseconds: Int? = nil
    var historicalPriorSamples: Int = 0

    var effectiveStartupMilliseconds: Int? {
        ewmaStartupMilliseconds ?? averageStartupMilliseconds
    }

    var hasHealthyRangeEvidence: Bool {
        !isDegraded && recentFailures == 0 && recentBufferingEvents == 0
            && (goodStartups > 0 || medianRecentNativeRangeBodyMilliseconds != nil)
    }

    static func empty(
        host: String,
        historicalPriorStartupMilliseconds: Int? = nil,
        historicalPriorSamples: Int = 0
    ) -> PlaybackCDNRouteHealthSummary {
        PlaybackCDNRouteHealthSummary(
            host: host, trustedSamples: 0, recentFailures: 0, goodStartups: 0, slowStartups: 0, bufferingEvents: 0,
            recentBufferingEvents: 0, averageStartupMilliseconds: nil, score: .infinity, isDegraded: false,
            isTrustedCandidate: false, totalFailures: 0,
            ewmaStartupMilliseconds: nil,
            historicalPriorStartupMilliseconds: historicalPriorStartupMilliseconds,
            historicalPriorSamples: historicalPriorSamples)
    }
}

nonisolated struct PlaybackCDNRouteHealthModel: Codable, Equatable, Sendable {
    static let sampleTTL: TimeInterval = 24 * 60 * 60
    static let recentWindow: TimeInterval = 30 * 60
    static let candidateWindow: TimeInterval = 2 * 60 * 60
    static let minimumTrustedSamples = 4
    static let minimumCandidateSamples = 3
    static let demotionMargin = 90.0
    static let maxSamplesPerHost = 40
    static let maxHosts = 256
    private(set) var samplesByKey: [String: [PlaybackCDNRouteHealthSample]] = [:]
    // Only samplesByKey and stickyPrimaryByScope describe measurements on this live path.
    // Keep prior launches separate even when their generation numbers happen to match.
    private(set) var historicalSamplesByKey: [String: [PlaybackCDNRouteHealthSample]] = [:]
    private(set) var stickyPrimaryByScope: [String: String] = [:]
    // Actual clean URL evidence is live-path only. Host-only historical samples
    // cannot prove the absence of an MCDN query or a real successful media leg.
    private struct RegionalWitness: Equatable, Sendable {
        let region:PlaybackCDNRegionalPreference.DeclaredRegion
        let sample:PlaybackCDNRouteHealthSample
    }
    private var regionalWitnesses:[String:[RegionalWitness]]=[:]

    enum CodingKeys: String, CodingKey { case samplesByKey, stickyPrimaryByScope }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        samplesByKey =
            try container.decodeIfPresent([String: [PlaybackCDNRouteHealthSample]].self, forKey: .samplesByKey)
            ?? [:]
        stickyPrimaryByScope =
            try container.decodeIfPresent([String: String].self, forKey: .stickyPrimaryByScope) ?? [:]
    }

    mutating func record(
        _ sample: PlaybackCDNRouteHealthSample, scope: PlaybackCDNRouteHealthScope, now: Date = Date(),
        cleanRegionalProofURL:URL?=nil
    ) {
        guard let host = PlaybackCDNRouteEndpoint.hostOnly(sample.host), !scope.isUnknown else { return }
        let normalized = PlaybackCDNRouteHealthSample(
            host: host, networkClass: scope.networkClass, recordedAt: sample.recordedAt, succeeded: sample.succeeded,
            isStartup: sample.isStartup, slowStartup: sample.isStartup && sample.slowStartup,
            buffered: sample.succeeded && sample.buffered,
            startupMilliseconds: sample.isStartup ? sample.startupMilliseconds : nil,
            nativeVideoLegToFirstObservedBodyMilliseconds: sample.succeeded && !sample.isStartup
                ? sample.nativeVideoLegToFirstObservedBodyMilliseconds.flatMap { (0...60_000).contains($0) ? $0 : nil } : nil)
        let key = Self.key(host: host, scope: scope)
        // Reject samples outside authoritative [now - sampleTTL, now + 120s] so expired or
        // future-skewed timestamps never evict valid history or pollute the active store.
        guard now.timeIntervalSince(normalized.recordedAt) <= Self.sampleTTL,
              normalized.recordedAt <= now.addingTimeInterval(120)
        else { return }
        var list = (samplesByKey[key] ?? []).filter {
            now.timeIntervalSince($0.recordedAt) <= Self.sampleTTL
                && $0.recordedAt <= now.addingTimeInterval(120)
        }
        list.append(normalized)
        if list.count > Self.maxSamplesPerHost { list.removeFirst(list.count - Self.maxSamplesPerHost) }
        samplesByKey[key] = list
        var witnesses=(regionalWitnesses[key] ?? []).filter{ list.contains($0.sample) }
        if let url=cleanRegionalProofURL,PlaybackCDNRouteEndpoint.hostOnly(url.host)==host,
           let region=PlaybackCDNRegionalPreference.DeclaredRegion.parse(url),
           normalized.succeeded,!normalized.slowStartup,!normalized.buffered,
           (normalized.isStartup && normalized.startupMilliseconds.map{(1...899).contains($0)}==true)
            || (!normalized.isStartup && normalized.nativeVideoLegToFirstObservedBodyMilliseconds.map{(0...60_000).contains($0)}==true) {
            let witness=RegionalWitness(region:region,sample:normalized)
            if !witnesses.contains(witness){witnesses.append(witness)}
        }
        regionalWitnesses[key]=witnesses.isEmpty ? nil:witnesses
        if samplesByKey.count > Self.maxHosts {
            let excess = samplesByKey.count - Self.maxHosts
            let oldestKeys = samplesByKey.sorted {
                ($0.value.last?.recordedAt ?? .distantPast) < ($1.value.last?.recordedAt ?? .distantPast)
            }.prefix(excess).map(\.key)
            for key in oldestKeys { samplesByKey.removeValue(forKey:key);regionalWitnesses.removeValue(forKey:key) }
        }
    }

    /// A conservative observed-route preference; not device geolocation.
    /// Require repeated fast starts on one clean exact host, separately
    /// corroborated by a real native body leg, all on this path generation.
    func learnedRegionalPreference(scope:PlaybackCDNRouteHealthScope,now:Date=Date())->PlaybackCDNRegionalPreference {
        guard ["wifi","cellular"].contains(scope.networkClass) else{return .automatic}
        var regions=Set<String>(),carriers=Set<String>()
        for (key,witnesses) in regionalWitnesses where key.hasPrefix(scope.key+"|") {
            let recent=witnesses.filter {
                let age=now.timeIntervalSince($0.sample.recordedAt)
                return age>=0 && age<=Self.candidateWindow
            }
            guard let route=recent.first?.region,recent.allSatisfy({$0.region==route}),
                  recent.contains(where:{!$0.sample.isStartup && $0.sample.nativeVideoLegToFirstObservedBodyMilliseconds != nil})
            else{continue}
            let health=summary(host:recent.first?.sample.host,scope:scope,now:now)
            guard health.trustedSamples>=Self.minimumTrustedSamples,health.isTrustedCandidate,
                  PlaybackCDNRegionalPreference.canPreferCleanHealth(health) else{continue}
            let starts=recent.filter{$0.sample.isStartup}.map{$0.sample.recordedAt}.sorted()
            var count=0,last:Date?
            for startedAt in starts where last.map({startedAt.timeIntervalSince($0)>=10}) != false {
                count+=1;last=startedAt
            }
            guard count>=3 else{continue}
            regions.insert(route.region);carriers.insert(route.carrier)
        }
        guard regions.count==1,let region=regions.first else{return .automatic}
        return .init(regionCodes:[],carrierCode:nil,learnedRouteAffinity:.init(region:region,
            carrier:carriers.count==1 ? carriers.first:nil))
    }

    private static func computeEWMA(_ values: [Int], alpha: Double = 0.45) -> Int? {
        guard let first = values.first else { return nil }
        var acc = Double(first)
        for value in values.dropFirst() {
            acc = alpha * Double(value) + (1.0 - alpha) * acc
        }
        return Int(acc.rounded())
    }

    private func historicalPrior(
        host: String, scope: PlaybackCDNRouteHealthScope, now: Date
    ) -> (startupMs: Int, sampleCount: Int)? {
        guard !scope.isUnknown else { return nil }
        let networkPrefix = "\(scope.networkClass)|\(scope.protocolFamily)|"
        let hostSuffix = "|\(host)"
        var startupValues: [(Date, Int)] = []
        for (rawKey, list) in historicalSamplesByKey where rawKey.hasPrefix(networkPrefix) && rawKey.hasSuffix(hostSuffix) {
            for sample in list where sample.succeeded && sample.isStartup && !sample.buffered {
                let age = now.timeIntervalSince(sample.recordedAt)
                guard age >= 0, age <= Self.sampleTTL, sample.recordedAt <= now.addingTimeInterval(120),
                      let ms = sample.startupMilliseconds, ms > 0 else { continue }
                startupValues.append((sample.recordedAt, ms))
            }
        }
        guard !startupValues.isEmpty else { return nil }
        let sorted = startupValues.sorted { $0.0 < $1.0 }
        guard let ewma = Self.computeEWMA(sorted.map(\.1), alpha: 0.45) else { return nil }
        return (ewma, sorted.count)
    }

    func summary(host rawHost: String?, scope: PlaybackCDNRouteHealthScope, now: Date = Date())
        -> PlaybackCDNRouteHealthSummary
    {
        guard let host = PlaybackCDNRouteEndpoint.hostOnly(rawHost), !scope.isUnknown else {
            return .empty(host: rawHost ?? "")
        }
        let samples = (samplesByKey[Self.key(host: host, scope: scope)] ?? []).filter {
            now.timeIntervalSince($0.recordedAt) <= Self.sampleTTL && $0.recordedAt <= now.addingTimeInterval(120)
        }
        guard !samples.isEmpty else {
            let prior = historicalPrior(host: host, scope: scope, now: now)
            return .empty(
                host: host,
                historicalPriorStartupMilliseconds: prior?.startupMs,
                historicalPriorSamples: prior?.sampleCount ?? 0)
        }
        let recent = samples.filter { now.timeIntervalSince($0.recordedAt) <= Self.recentWindow }
        let recentCandidates = samples.filter { now.timeIntervalSince($0.recordedAt) <= Self.candidateWindow }
        let failures = samples.filter { !$0.succeeded }.count
        let recentFailures = recent.filter { !$0.succeeded }.count
        let startups = samples.filter { $0.succeeded && $0.isStartup }
        let goodStartups = startups.filter { !$0.slowStartup }.count
        let slowStartups = startups.filter { $0.slowStartup }.count
        let recentSlowStartups = recent.filter { $0.succeeded && $0.isStartup && $0.slowStartup }.count
        let bufferingEvents = samples.filter { $0.succeeded && $0.buffered }.count
        let recentBuffering = recent.filter { $0.succeeded && $0.buffered }.count
        let durations = startups.compactMap(\.startupMilliseconds)
        let nativeRangeDurations = recent.compactMap(\.nativeVideoLegToFirstObservedBodyMilliseconds).sorted()
        let medianNativeRangeBody = nativeRangeDurations.isEmpty
            ? nil : nativeRangeDurations[(nativeRangeDurations.count - 1) / 2]
        let averageStartup =
            durations.isEmpty ? nil : Int((Double(durations.reduce(0, +)) / Double(durations.count)).rounded())
        let ewmaSourceStartups = recentCandidates.filter { $0.succeeded && $0.isStartup }
        let orderedStartupDurations = (ewmaSourceStartups.isEmpty ? startups : ewmaSourceStartups)
            .sorted { $0.recordedAt < $1.recordedAt }
            .compactMap(\.startupMilliseconds)
        let rawEWMA = Self.computeEWMA(orderedStartupDurations, alpha: 0.45)
        let ewmaStartup: Int?
        if let rawEWMA, let medianNativeRangeBody, orderedStartupDurations.count < 3 {
            ewmaStartup = Int((0.7 * Double(rawEWMA) + 0.3 * Double(medianNativeRangeBody)).rounded())
        } else {
            ewmaStartup = rawEWMA ?? medianNativeRangeBody
        }
        let count = Double(samples.count)
        let failureRate = (Double(failures) + 0.05) / (count + 2.0)
        let bufferingRate = (Double(bufferingEvents) + 0.05) / (count + 2.0)
        let slowStartupRate = startups.isEmpty ? 0.25 : (Double(slowStartups) + 0.05) / (Double(startups.count) + 2.0)
        let effectiveStartup = ewmaStartup ?? averageStartup
        let singleSampleUncertaintyPenalty = samples.count == 1 ? 18.0 : 0.0
        let latencyTerm = min(Double(effectiveStartup ?? 1_600) + singleSampleUncertaintyPenalty, 2_500) * 1.0
        let recentPenalty = Double(min(recentFailures, 4)) * 120 + Double(min(recentBuffering, 4)) * 70
        let score =
            failureRate * 1_400 + bufferingRate * 900 + slowStartupRate * 350 + latencyTerm + recentPenalty
        let recovered = Self.hasRecovered(samples: samples, now: now)
        let hasSustainedDegradation =
            (failures >= 2 && recentFailures > 0)
            || (slowStartups >= 2 && recentSlowStartups > 0)
            || (bufferingEvents >= 2 && recentBuffering > 0)
        let isDegraded =
            samples.count >= Self.minimumCandidateSamples && !recovered && hasSustainedDegradation
        return PlaybackCDNRouteHealthSummary(
            host: host, trustedSamples: samples.count, recentFailures: recentFailures, goodStartups: goodStartups,
            slowStartups: slowStartups, bufferingEvents: bufferingEvents, recentBufferingEvents: recentBuffering,
            averageStartupMilliseconds: averageStartup, score: score, isDegraded: isDegraded,
            isTrustedCandidate: recentCandidates.count >= Self.minimumCandidateSamples, totalFailures: failures,
            medianRecentNativeRangeBodyMilliseconds: medianNativeRangeBody,
            ewmaStartupMilliseconds: ewmaStartup)
    }

    mutating func orderedURLs(
        _ candidates: [URL], fallbackOrder: [URL]? = nil, scope: PlaybackCDNRouteHealthScope, now: Date = Date()
    ) -> [URL] {
        guard !scope.isUnknown else { return fallbackOrder ?? candidates }
        let base = fallbackOrder ?? candidates
        guard base.count > 1, let primary = base.first, let primaryHost = primary.host else { return base }
        let stickyURL = stickyPrimaryByScope[scope.key].flatMap { host in
            candidates.first { PlaybackCDNRouteEndpoint.hostOnly($0.host) == host }
        }
        let stickySummary = stickyURL.map { summary(host: $0.host, scope: scope, now: now) }
        let stickyIsDegraded = stickySummary?.isDegraded == true
        let stickyHasRecentTrust = (stickySummary?.isTrustedCandidate ?? false) && !stickyIsDegraded
        let primarySummary = summary(host: primaryHost, scope: scope, now: now)
        let primaryRecovered = hasRecovered(host: primaryHost, scope: scope, now: now)
        let primaryDegraded = primarySummary.trustedSamples >= Self.minimumTrustedSamples && primarySummary.isDegraded
        if stickyURL == nil { stickyPrimaryByScope.removeValue(forKey: scope.key) }
        if !primaryDegraded {
            if stickyIsDegraded {
                stickyPrimaryByScope.removeValue(forKey: scope.key)
                return base
            }
            if let stickyURL, stickyURL != base.first, stickyHasRecentTrust, !primaryRecovered {
                return [stickyURL] + base.filter { $0 != stickyURL }
            }
            if stickyURL == nil || !stickyHasRecentTrust || primaryRecovered {
                stickyPrimaryByScope.removeValue(forKey: scope.key)
            }
            return base
        }
        let challengers = base.dropFirst().compactMap { url -> (url: URL, summary: PlaybackCDNRouteHealthSummary)? in
            let candidate = summary(host: url.host, scope: scope, now: now)
            guard candidate.isTrustedCandidate, !candidate.isDegraded else { return nil }
            return (url, candidate)
        }
        if let best = challengers.min(by: { lhs, rhs in
            abs(lhs.summary.score - rhs.summary.score) > 0.01
                ? lhs.summary.score < rhs.summary.score : lhs.url.absoluteString < rhs.url.absoluteString
        }) {
            let challenger = best.summary
            let clearlyMoreStable =
                challenger.recentFailures < primarySummary.recentFailures
                || (challenger.recentFailures <= primarySummary.recentFailures
                    && challenger.recentBufferingEvents <= primarySummary.recentBufferingEvents
                    && challenger.goodStartups > primarySummary.goodStartups)
            if clearlyMoreStable, primarySummary.score - challenger.score >= Self.demotionMargin {
                stickyPrimaryByScope[scope.key] = challenger.host
                return [best.url] + base.filter { $0 != best.url }
            }
        }
        if let stickyURL, stickyURL != base.first, stickyHasRecentTrust, !stickyIsDegraded {
            return [stickyURL] + base.filter { $0 != stickyURL }
        }
        if stickyURL != nil, stickyIsDegraded || !stickyHasRecentTrust {
            stickyPrimaryByScope.removeValue(forKey: scope.key)
        }
        return base
    }

    func hasTrustedEvidence(_ candidates: [URL], scope: PlaybackCDNRouteHealthScope, now: Date = Date()) -> Bool {
        guard !scope.isUnknown else { return false }
        return candidates.contains {
            summary(host: $0.host, scope: scope, now: now).isTrustedCandidate
        }
    }

    func hasAnyTrustedEvidence(scope: PlaybackCDNRouteHealthScope, now: Date = Date()) -> Bool {
        guard !scope.isUnknown else { return false }
        let prefix = scope.key + "|"
        return samplesByKey.contains { key, samples in
            guard key.hasPrefix(prefix) else { return false }
            return samples.filter {
                now.timeIntervalSince($0.recordedAt) <= Self.candidateWindow
                    && $0.recordedAt <= now.addingTimeInterval(120)
            }.count >= Self.minimumCandidateSamples
        }
    }

    func hasDegradedServingEvidence(
        host rawHost: String?, scope: PlaybackCDNRouteHealthScope, now: Date = Date()
    ) -> Bool {
        guard let host = PlaybackCDNRouteEndpoint.hostOnly(rawHost), !scope.isUnknown else { return false }
        let summary = summary(host: host, scope: scope, now: now)
        return summary.trustedSamples >= Self.minimumTrustedSamples && summary.isDegraded
    }

    func trustedHealthyUPOSHosts(scope: PlaybackCDNRouteHealthScope, now: Date = Date()) -> [String] {
        guard !scope.isUnknown else { return [] }
        let prefix = scope.key + "|"
        var candidates: [(host: String, avgMs: Int, score: Double)] = []
        for key in samplesByKey.keys where key.hasPrefix(prefix) {
            let host = String(key.dropFirst(prefix.count))
            guard MPVDeclaredAutoRoutePlan.isEligibleUPOSMirrorHost(host) else { continue }
            let hostSummary = summary(host: host, scope: scope, now: now)
            guard hostSummary.isTrustedCandidate,
                  !hostSummary.isDegraded,
                  hostSummary.recentFailures == 0
            else { continue }
            candidates.append((host, hostSummary.averageStartupMilliseconds ?? Int.max, hostSummary.score))
        }
        return candidates.sorted { lhs, rhs in
            if lhs.avgMs != rhs.avgMs { return lhs.avgMs < rhs.avgMs }
            if abs(lhs.score - rhs.score) > 0.01 { return lhs.score < rhs.score }
            return lhs.host < rhs.host
        }.map(\.host)
    }

    /// Returns up to `limit` fastest observed healthy UPOS origins (`https://<host>/`) for the
    /// active network generation so `MPVRelaySharedSessionPool.preconnectOrigins` can warm real
    /// observed hosts without ever synthesizing or hardcoding CDN hostnames.
    func topHealthyPreconnectOrigins(
        scope: PlaybackCDNRouteHealthScope,
        limit: Int = 3,
        now: Date = Date()
    ) -> [URL] {
        guard !scope.isUnknown, limit > 0 else { return [] }
        let prefix = scope.key + "|"
        let fastThreshold = MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds
        var candidates: [(host: String, avgMs: Int, score: Double)] = []
        for key in samplesByKey.keys where key.hasPrefix(prefix) {
            let host = String(key.dropFirst(prefix.count))
            guard MPVDeclaredAutoRoutePlan.isEligibleUPOSMirrorHost(host) else { continue }
            let hostSummary = summary(host: host, scope: scope, now: now)
            guard hostSummary.trustedSamples >= 1,
                  !hostSummary.isDegraded,
                  hostSummary.recentFailures == 0,
                  hostSummary.recentBufferingEvents == 0,
                  hostSummary.averageStartupMilliseconds.map({ $0 < fastThreshold }) ?? (hostSummary.goodStartups > 0)
            else { continue }
            candidates.append((host, hostSummary.averageStartupMilliseconds ?? Int.max, hostSummary.score))
        }
        return candidates.sorted { lhs, rhs in
            if lhs.avgMs != rhs.avgMs { return lhs.avgMs < rhs.avgMs }
            if abs(lhs.score - rhs.score) > 0.01 { return lhs.score < rhs.score }
            return lhs.host < rhs.host
        }
        .prefix(limit)
        .compactMap { URL(string: "https://\($0.host)/") }
    }

    func hasRecovered(host rawHost: String?, scope: PlaybackCDNRouteHealthScope, now: Date = Date()) -> Bool {
        guard let host = PlaybackCDNRouteEndpoint.hostOnly(rawHost), !scope.isUnknown else { return false }
        let samples = (samplesByKey[Self.key(host: host, scope: scope)] ?? []).filter {
            now.timeIntervalSince($0.recordedAt) <= Self.sampleTTL && $0.recordedAt <= now.addingTimeInterval(120)
        }
        return Self.hasRecovered(samples: samples, now: now)
    }

    private static func hasRecovered(samples: [PlaybackCDNRouteHealthSample], now: Date) -> Bool {
        let sorted = samples.sorted { $0.recordedAt < $1.recordedAt }
        let lastBadAt = sorted.last {
            !$0.succeeded || ($0.isStartup && $0.slowStartup) || ($0.succeeded && $0.buffered)
        }?.recordedAt ?? .distantPast
        // Keep recovery validity aligned with sampleTTL (24h) so a recovered primary does not
        // silently relapse after candidateWindow (2h) with zero new failures. Count only
        // distinct real startup timestamps that succeeded without slow startup or buffering.
        let fastThreshold = MPVStableVideoRangeRelayPolicy.slowStartupPreflightMilliseconds
        var distinctGoodTimestamps = Set<Date>()
        for sample in sorted where
            sample.recordedAt > lastBadAt
            && sample.succeeded
            && sample.isStartup
            && !sample.slowStartup
            && !sample.buffered
            && (sample.startupMilliseconds.map { $0 < fastThreshold } ?? true)
            && now.timeIntervalSince(sample.recordedAt) <= Self.sampleTTL
            && sample.recordedAt <= now.addingTimeInterval(120)
        {
            distinctGoodTimestamps.insert(sample.recordedAt)
        }
        return distinctGoodTimestamps.count >= 2
    }

    private static func key(host: String, scope: PlaybackCDNRouteHealthScope) -> String {
        "\(scope.key)|\(host.lowercased())"
    }

    /// Produces a generation-free disk representation keyed by `networkClass|protocolFamily`
    /// so cross-launch JSON entries never collide with or orphan in-memory `networkGeneration` epochs.
    func persistedForDisk(now: Date = Date()) -> PlaybackCDNRouteHealthModel {
        var persisted = PlaybackCDNRouteHealthModel()
        var mergedSamples: [String: [PlaybackCDNRouteHealthSample]] = [:]
        let allSamples = historicalSamplesByKey.merging(samplesByKey, uniquingKeysWith: +)
        for (rawKey, samples) in allSamples {
            let parts = rawKey.split(separator: "|", omittingEmptySubsequences: false)
            let persistentKey: String
            if parts.count >= 4 {
                let host = parts[3...].joined(separator: "|")
                persistentKey = "\(parts[0])|\(parts[1])|\(host)"
            } else if parts.count == 3 {
                persistentKey = rawKey
            } else {
                continue
            }
            let valid = samples.filter {
                now.timeIntervalSince($0.recordedAt) <= Self.sampleTTL && $0.recordedAt <= now.addingTimeInterval(120)
            }
            guard !valid.isEmpty else { continue }
            mergedSamples[persistentKey, default: []].append(contentsOf: valid)
        }
        for (persistentKey, combined) in mergedSamples {
            let sorted = combined.sorted { $0.recordedAt < $1.recordedAt }
            var deduped: [PlaybackCDNRouteHealthSample] = []
            deduped.reserveCapacity(min(sorted.count, Self.maxSamplesPerHost))
            for sample in sorted where deduped.last != sample {
                deduped.append(sample)
            }
            if deduped.count > Self.maxSamplesPerHost {
                deduped.removeFirst(deduped.count - Self.maxSamplesPerHost)
            }
            persisted.samplesByKey[persistentKey] = deduped
        }
        if persisted.samplesByKey.count > Self.maxHosts {
            let excess = persisted.samplesByKey.count - Self.maxHosts
            let oldestKeys = persisted.samplesByKey.sorted {
                ($0.value.last?.recordedAt ?? .distantPast) < ($1.value.last?.recordedAt ?? .distantPast)
            }.prefix(excess).map(\.key)
            for key in oldestKeys { persisted.samplesByKey.removeValue(forKey: key) }
        }
        var bestStickyByPersistentScope: [String: (generation: UInt64, host: String)] = [:]
        for (rawScopeKey, host) in stickyPrimaryByScope {
            let persistentScope = PlaybackCDNRouteHealthScope.persistentScopeKey(from: rawScopeKey)
            let generation = PlaybackCDNRouteHealthScope.parsedGeneration(fromScopeKey: rawScopeKey)
            if let existing = bestStickyByPersistentScope[persistentScope], existing.generation > generation {
                continue
            }
            bestStickyByPersistentScope[persistentScope] = (generation, host)
        }
        for (persistentScope, entry) in bestStickyByPersistentScope {
            persisted.stickyPrimaryByScope[persistentScope] = entry.host
        }
        return persisted
    }

    /// A network class and address family cannot identify the current Wi-Fi or cellular path.
    /// Restore history for persistence only. A sticky promotion must be earned again on this path.
    func rehydratedFromDisk(networkGeneration: UInt64 = 0, now: Date = Date()) -> PlaybackCDNRouteHealthModel {
        let normalized = persistedForDisk(now: now)
        var hydrated = PlaybackCDNRouteHealthModel()
        for (persistentKey, samples) in normalized.samplesByKey {
            let parts = persistentKey.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { continue }
            let host = parts[2...].joined(separator: "|")
            let sessionKey = "\(parts[0])|\(parts[1])|\(networkGeneration)|\(host)"
            hydrated.historicalSamplesByKey[sessionKey] = samples
        }
        return hydrated
    }
}

nonisolated enum PlaybackCDNEffectiveSelection {
    static func resolve(
        setting: PlaybackCDNPreference, recommendation: PlaybackCDNPreference?,
        scope: PlaybackCDNRouteHealthScope = .current()
    ) -> PlaybackCDNPreference {
        guard setting == .automatic else { return setting }
        guard let recommendation, recommendation != .automatic else { return .automatic }
        guard let host = recommendation.host,
            PlaybackCDNRouteHealthStore.shared.hasDegradedServingEvidence(host: host, scope: scope)
        else { return recommendation }
        return .automatic
    }
}

nonisolated enum PlaybackCDNStartupEvidencePolicy {
    static func shouldRecordHedgeCancellation(
        started: Bool, cancelled: Bool, cancelledByHedge: Bool, isStartupCritical: Bool,
        elapsedMilliseconds: Double,
        hedgeDelayMilliseconds: Double
    ) -> Bool {
        started && cancelled && cancelledByHedge && isStartupCritical
            && elapsedMilliseconds >= max(hedgeDelayMilliseconds, 0)
    }

    static func attributionHost(requestedURL: URL, responderHost: String?) -> String? {
        PlaybackCDNRouteEndpoint.hostOnly(responderHost ?? requestedURL.host)
    }
}

nonisolated final class PlaybackCDNRouteHealthStore: @unchecked Sendable {
    static let shared = PlaybackCDNRouteHealthStore()
    private static let persistDebounceNanoseconds: UInt64 = 5_000_000_000
    private let lock = NSLock()
    private let storeURL: URL
    private var model = PlaybackCDNRouteHealthModel()
    private var hasLoadedStore = false
    private var persistTask: Task<Void, Never>?
    private var persistDirty = false
    private var backgroundObserver: NSObjectProtocol?

    init(directory: URL? = nil) {
        let defaultDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        storeURL = (directory ?? defaultDirectory).appendingPathComponent("PlaybackCDNRouteHealth-v3.json")
        #if canImport(UIKit)
            if directory == nil {
                backgroundObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
                ) { [weak self] _ in
                    self?.flushPendingPersistAsync()
                }
            }
        #endif
    }

    deinit {
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        persistTask?.cancel()
    }

    func preload() {
        loadStoreIfNeeded()
    }

    func record(
        url: URL?, scope: PlaybackCDNRouteHealthScope, succeeded: Bool, isStartup: Bool = false,
        slowStartup: Bool = false, buffered: Bool = false, startupMilliseconds: Int? = nil,
        nativeVideoLegToFirstObservedBodyMilliseconds: Int? = nil, now: Date = Date()
    ) {
        guard let host = url?.host else { return }
        recordObserved(
            host: host, scope: scope, succeeded: succeeded, isStartup: isStartup, slowStartup: slowStartup,
            buffered: buffered, startupMilliseconds: startupMilliseconds,
            nativeVideoLegToFirstObservedBodyMilliseconds: nativeVideoLegToFirstObservedBodyMilliseconds, now: now,
            cleanRegionalProofURL:url)
    }

    func record(
        host: String?, scope: PlaybackCDNRouteHealthScope, succeeded: Bool, isStartup: Bool = false,
        slowStartup: Bool = false, buffered: Bool = false, startupMilliseconds: Int? = nil,
        nativeVideoLegToFirstObservedBodyMilliseconds: Int? = nil, now: Date = Date()
    ) {
        recordObserved(host:host,scope:scope,succeeded:succeeded,isStartup:isStartup,slowStartup:slowStartup,
            buffered:buffered,startupMilliseconds:startupMilliseconds,
            nativeVideoLegToFirstObservedBodyMilliseconds:nativeVideoLegToFirstObservedBodyMilliseconds,now:now,
            cleanRegionalProofURL:nil)
    }
    private func recordObserved(host:String?,scope:PlaybackCDNRouteHealthScope,succeeded:Bool,isStartup:Bool,
        slowStartup:Bool,buffered:Bool,startupMilliseconds:Int?,nativeVideoLegToFirstObservedBodyMilliseconds:Int?,
        now:Date,cleanRegionalProofURL:URL?) {
        guard let host else { return }
        guard NetworkPathSnapshot.shared.networkUnavailable != true else { return }
        loadStoreIfNeeded()
        lock.withLock {
            model.record(
                PlaybackCDNRouteHealthSample(
                    host: host, networkClass: scope.networkClass, recordedAt: now, succeeded: succeeded,
                    isStartup: isStartup, slowStartup: slowStartup, buffered: buffered,
                    startupMilliseconds: startupMilliseconds,
                    nativeVideoLegToFirstObservedBodyMilliseconds: nativeVideoLegToFirstObservedBodyMilliseconds),
                scope: scope, now: now, cleanRegionalProofURL:scope.isCurrent() ? cleanRegionalProofURL:nil)
            persistDirty = true
        }
        schedulePersist()
    }

    func learnedRegionalPreference(scope:PlaybackCDNRouteHealthScope,now:Date=Date())->PlaybackCDNRegionalPreference {
        guard scope.isCurrent(),NetworkPathSnapshot.shared.networkUnavailable != true else{return .automatic}
        loadStoreIfNeeded()
        return lock.withLock {
            guard scope.isCurrent(),NetworkPathSnapshot.shared.networkUnavailable != true else{return .automatic}
            return model.learnedRegionalPreference(scope:scope,now:now)
        }
    }

    func summary(host: String?, scope: PlaybackCDNRouteHealthScope, now: Date = Date())
        -> PlaybackCDNRouteHealthSummary
    {
        loadStoreIfNeeded()
        return lock.withLock { model.summary(host: host, scope: scope, now: now) }
    }

    func currentRangeHealth(hosts: Set<String>) -> [String: PlaybackCDNRouteHealthSummary] {
        let scope = PlaybackCDNRouteHealthScope.current()
        guard !scope.isUnknown else { return [:] }
        loadStoreIfNeeded()
        return lock.withLock {
            guard scope.isCurrent() else { return [:] }
            let now = Date()
            return Dictionary(uniqueKeysWithValues: hosts.map { ($0, model.summary(host: $0, scope: scope, now: now)) })
        }
    }

    func orderedURLs(
        _ candidates: [URL], fallbackOrder: [URL]? = nil, scope: PlaybackCDNRouteHealthScope, now: Date = Date()
    ) -> [URL] {
        loadStoreIfNeeded()
        return lock.withLock {
            model.orderedURLs(candidates, fallbackOrder: fallbackOrder, scope: scope, now: now)
        }
    }

    func hasTrustedEvidence(_ candidates: [URL], scope: PlaybackCDNRouteHealthScope, now: Date = Date()) -> Bool {
        loadStoreIfNeeded()
        return lock.withLock { model.hasTrustedEvidence(candidates, scope: scope, now: now) }
    }

    func hasAnyTrustedEvidence(scope: PlaybackCDNRouteHealthScope, now: Date = Date()) -> Bool {
        loadStoreIfNeeded()
        return lock.withLock { model.hasAnyTrustedEvidence(scope: scope, now: now) }
    }

    func hasDegradedServingEvidence(
        host rawHost: String?, scope: PlaybackCDNRouteHealthScope, now: Date = Date()
    ) -> Bool {
        loadStoreIfNeeded()
        return lock.withLock { model.hasDegradedServingEvidence(host: rawHost, scope: scope, now: now) }
    }

    func trustedHealthyUPOSHosts(scope: PlaybackCDNRouteHealthScope, now: Date = Date()) -> [String] {
        loadStoreIfNeeded()
        return lock.withLock { model.trustedHealthyUPOSHosts(scope: scope, now: now) }
    }

    func topHealthyPreconnectOrigins(
        scope: PlaybackCDNRouteHealthScope = .current(),
        limit: Int = 3,
        now: Date = Date()
    ) -> [URL] {
        loadStoreIfNeeded()
        return lock.withLock { model.topHealthyPreconnectOrigins(scope: scope, limit: limit, now: now) }
    }

    func resetForTesting() {
        let pendingTask = lock.withLock { () -> Task<Void, Never>? in
            let task = persistTask
            persistTask = nil
            model = PlaybackCDNRouteHealthModel()
            persistDirty = false
            return task
        }
        pendingTask?.cancel()
    }

    private func loadStoreIfNeeded() {
        guard !lock.withLock({ hasLoadedStore }) else { return }
        let loadedModel: PlaybackCDNRouteHealthModel?
        if let data = try? Data(contentsOf: storeURL),
            let loaded = try? JSONDecoder().decode(PlaybackCDNRouteHealthModel.self, from: data)
        {
            loadedModel = loaded.rehydratedFromDisk(networkGeneration: NetworkPathSnapshot.shared.networkGeneration)
        } else {
            loadedModel = nil
        }
        lock.withLock {
            guard !hasLoadedStore else { return }
            if let loadedModel { model = loadedModel }
            hasLoadedStore = true
        }
    }

    func flushPendingPersist() {
        let pendingTask = lock.withLock { () -> Task<Void, Never>? in
            let task = persistTask
            persistTask = nil
            return task
        }
        pendingTask?.cancel()
        persistDirtySnapshotIfNeeded()
    }

    private func flushPendingPersistAsync() {
        let shouldFlush = lock.withLock { () -> Bool in
            guard persistDirty else { return false }
            persistTask?.cancel()
            persistTask = nil
            return true
        }
        guard shouldFlush else { return }
        let store = self
        Task.detached(priority: .utility) {
            store.persistDirtySnapshotIfNeeded()
        }
    }

    private func persistDirtySnapshotIfNeeded() {
        let snapshot = lock.withLock { () -> PlaybackCDNRouteHealthModel? in
            guard persistDirty else { return nil }
            persistDirty = false
            return model
        }
        guard let snapshot else { return }
        let diskSnapshot = snapshot.persistedForDisk()
        try? FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(diskSnapshot).write(to: storeURL, options: .atomic)
    }

    private func schedulePersist() {
        guard lock.withLock({ persistTask == nil }) else { return }
        let store = self
        let task = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: Self.persistDebounceNanoseconds)
            guard !Task.isCancelled else { return }
            store.persistDirtySnapshotIfNeeded()
            let reschedule = store.lock.withLock { () -> Bool in
                store.persistTask = nil
                return store.persistDirty
            }
            if reschedule { store.schedulePersist() }
        }
        lock.withLock { persistTask = task }
    }
}

/// Session-scoped, in-memory avoidance tracker for external audio hosts that failed
/// open/verification in the current `(networkClass, protocolFamily, networkGeneration)` scope.
/// Ephemeral per-network-generation soft-demotion of video UPOS hosts that returned a
/// policy-disallowed 302 redirect. Immediate 1-strike TTL demotion avoids repeating the same
/// redirecting host 3x before PlaybackCDNRouteHealthModel's 3-sample degradation threshold trips.
nonisolated final class MPVVideoRedirectHostAvoidance: @unchecked Sendable {
    static let shared = MPVVideoRedirectHostAvoidance()
    static let defaultTTL: TimeInterval = 180

    private struct Key: Hashable, Sendable {
        let scopeKey: String
        let host: String
    }

    private struct Entry: Sendable {
        let generation: UInt64
        let expiresAt: Date
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var highestGeneration: UInt64 = 0

    private static func normalizedHost(_ raw: String?) -> String? {
        PlaybackCDNRouteEndpoint.hostOnly(raw)
    }

    func markAvoided(
        host rawHost: String?,
        scope: PlaybackCDNRouteHealthScope = .current(),
        ttl: TimeInterval = defaultTTL,
        now: Date = Date()
    ) {
        guard !scope.isUnknown, let host = Self.normalizedHost(rawHost), ttl > 0 else { return }
        lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return }
            if scope.networkGeneration > highestGeneration {
                highestGeneration = scope.networkGeneration
            }
            entries = entries.filter { _, entry in
                entry.generation == highestGeneration && entry.expiresAt > now
            }
            let key = Key(scopeKey: scope.key, host: host)
            let expiry = now.addingTimeInterval(ttl)
            let next = max(entries[key]?.expiresAt ?? .distantPast, expiry)
            entries[key] = Entry(generation: scope.networkGeneration, expiresAt: next)
        }
    }

    func avoidedHosts(scope: PlaybackCDNRouteHealthScope = .current(), now: Date = Date()) -> Set<String> {
        guard !scope.isUnknown else { return [] }
        return lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return [] }
            return Set(entries.compactMap { key, entry in
                key.scopeKey == scope.key && entry.generation == scope.networkGeneration && entry.expiresAt > now
                    ? key.host : nil
            })
        }
    }

    func reset() {
        lock.withLock {
            entries.removeAll()
            highestGeneration = 0
        }
    }
}

/// Ephemeral per-network-generation soft-demotion of UPOS hosts that exhibited a single severe
/// slow verified startup (>= 350ms) or 2 consecutive hedge losses. Soft demotion puts the host
/// into Tier 3 for 300s without hard-blocking playback when no faster declared candidate exists.
nonisolated final class MPVSlowStartupHostAvoidance: @unchecked Sendable {
    static let shared = MPVSlowStartupHostAvoidance()
    static let defaultTTL: TimeInterval = 300
    static let singleStrikeSlowStartupThresholdMilliseconds = 350
    static let consecutiveHedgeLossThreshold = 2

    private struct Key: Hashable, Sendable {
        let scopeKey: String
        let host: String
    }

    private struct Entry: Sendable {
        let generation: UInt64
        var expiresAt: Date?
        var consecutiveHedgeLosses: Int
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var highestGeneration: UInt64 = 0

    private static func normalizedHost(_ raw: String?) -> String? {
        PlaybackCDNRouteEndpoint.hostOnly(raw)
    }

    func recordVerifiedStartup(
        host rawHost: String?,
        startupMilliseconds: Int,
        scope: PlaybackCDNRouteHealthScope = .current(),
        now: Date = Date()
    ) {
        guard !scope.isUnknown, let host = Self.normalizedHost(rawHost), startupMilliseconds >= 0 else { return }
        lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return }
            if scope.networkGeneration > highestGeneration {
                highestGeneration = scope.networkGeneration
                entries.removeAll()
            }
            pruneLocked(now: now)
            let key = Key(scopeKey: scope.key, host: host)
            if startupMilliseconds >= Self.singleStrikeSlowStartupThresholdMilliseconds {
                let expiry = now.addingTimeInterval(Self.defaultTTL)
                let nextExpiry = max(entries[key]?.expiresAt ?? .distantPast, expiry)
                entries[key] = Entry(generation: scope.networkGeneration, expiresAt: nextExpiry, consecutiveHedgeLosses: 0)
            } else if startupMilliseconds < 180 {
                entries.removeValue(forKey: key)
            }
        }
    }

    func recordHedgeLoss(
        host rawHost: String?,
        scope: PlaybackCDNRouteHealthScope = .current(),
        ttl: TimeInterval = defaultTTL,
        now: Date = Date()
    ) {
        guard !scope.isUnknown, let host = Self.normalizedHost(rawHost), ttl > 0 else { return }
        lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return }
            if scope.networkGeneration > highestGeneration {
                highestGeneration = scope.networkGeneration
                entries.removeAll()
            }
            pruneLocked(now: now)
            let key = Key(scopeKey: scope.key, host: host)
            var entry = entries[key] ?? Entry(generation: scope.networkGeneration, expiresAt: nil, consecutiveHedgeLosses: 0)
            entry.consecutiveHedgeLosses += 1
            if entry.consecutiveHedgeLosses >= Self.consecutiveHedgeLossThreshold {
                let expiry = now.addingTimeInterval(ttl)
                entry.expiresAt = max(entry.expiresAt ?? .distantPast, expiry)
            }
            entries[key] = entry
        }
    }

    func markAvoided(
        host rawHost: String?,
        scope: PlaybackCDNRouteHealthScope = .current(),
        ttl: TimeInterval = defaultTTL,
        now: Date = Date()
    ) {
        guard !scope.isUnknown, let host = Self.normalizedHost(rawHost), ttl > 0 else { return }
        lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return }
            if scope.networkGeneration > highestGeneration {
                highestGeneration = scope.networkGeneration
                entries.removeAll()
            }
            pruneLocked(now: now)
            let key = Key(scopeKey: scope.key, host: host)
            let expiry = now.addingTimeInterval(ttl)
            let nextExpiry = max(entries[key]?.expiresAt ?? .distantPast, expiry)
            entries[key] = Entry(
                generation: scope.networkGeneration,
                expiresAt: nextExpiry,
                consecutiveHedgeLosses: entries[key]?.consecutiveHedgeLosses ?? 0)
        }
    }

    func avoidedHosts(scope: PlaybackCDNRouteHealthScope = .current(), now: Date = Date()) -> Set<String> {
        guard !scope.isUnknown else { return [] }
        return lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return [] }
            return Set(entries.compactMap { key, entry in
                guard key.scopeKey == scope.key,
                      entry.generation == scope.networkGeneration,
                      let expiresAt = entry.expiresAt,
                      expiresAt > now
                else { return nil }
                return key.host
            })
        }
    }

    func isAvoided(host rawHost: String?, scope: PlaybackCDNRouteHealthScope = .current(), now: Date = Date()) -> Bool {
        guard !scope.isUnknown, let host = Self.normalizedHost(rawHost) else { return false }
        return lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return false }
            let key = Key(scopeKey: scope.key, host: host)
            guard let entry = entries[key],
                  entry.generation == scope.networkGeneration,
                  let expiresAt = entry.expiresAt
            else { return false }
            return expiresAt > now
        }
    }

    func reset() {
        lock.withLock {
            entries.removeAll()
            highestGeneration = 0
        }
    }

    private func pruneLocked(now: Date) {
        entries = entries.filter { _, entry in
            entry.generation == highestGeneration
                && ((entry.expiresAt.map { $0 > now } ?? false) || entry.consecutiveHedgeLosses > 0)
        }
    }
}

/// Never persists to disk; automatically invalidates entries on TTL expiry or generation change.
nonisolated final class MPVExternalAudioHostAvoidance: @unchecked Sendable {
    static let shared = MPVExternalAudioHostAvoidance()
    static let defaultTTL: TimeInterval = 10 * 60

    private struct Key: Hashable, Sendable {
        let scopeKey: String
        let host: String
    }

    private struct Entry: Sendable {
        let scope: PlaybackCDNRouteHealthScope
        let expiresAt: Date
        let reason: String
        let confirmedExpiresAt: Date?
        var isConfirmedTransportFailure: Bool { confirmedExpiresAt != nil }
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]

    private static func normalizedHost(_ raw: String?) -> String? {
        PlaybackCDNRouteEndpoint.hostOnly(raw)
    }

    private var highestGeneration: UInt64 = 0

    private func pruneLocked(currentGeneration: UInt64, now: Date) {
        if currentGeneration > highestGeneration {
            highestGeneration = currentGeneration
        }
        entries = entries.filter { _, entry in
            entry.scope.networkGeneration == highestGeneration && entry.expiresAt > now
        }
    }

    func markAvoided(
        host rawHost: String?,
        scope: PlaybackCDNRouteHealthScope = .current(),
        reason: String,
        isConfirmedTransportFailure: Bool = false,
        ttl: TimeInterval = defaultTTL,
        now: Date = Date()
    ) {
        guard !scope.isUnknown, let host = Self.normalizedHost(rawHost), ttl > 0 else { return }
        lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return }
            pruneLocked(currentGeneration: scope.networkGeneration, now: now)
            let key = Key(scopeKey: scope.key, host: host)
            let newExpiry = now.addingTimeInterval(ttl)
            let existing = entries[key]
            // A soft/generic failure (`noTrack`/`noSampleRate`/`timeout`/`err`) must NEVER extend
            // an existing confirmed TLS/connect hard-failure TTL.
            let nextConfirmedExpiry: Date?
            if isConfirmedTransportFailure {
                nextConfirmedExpiry = max(existing?.confirmedExpiresAt ?? .distantPast, newExpiry)
            } else {
                nextConfirmedExpiry = existing?.confirmedExpiresAt.flatMap { $0 > now ? $0 : nil }
            }
            let nextExpiry = max(existing?.expiresAt ?? .distantPast, newExpiry)
            entries[key] = Entry(
                scope: scope,
                expiresAt: nextExpiry,
                reason: isConfirmedTransportFailure ? reason : (existing?.confirmedExpiresAt.map { $0 > now } == true ? existing!.reason : reason),
                confirmedExpiresAt: nextConfirmedExpiry)
        }
    }

    func clear(
        host rawHost: String?,
        scope: PlaybackCDNRouteHealthScope = .current(),
        now: Date = Date()
    ) {
        guard !scope.isUnknown, let host = Self.normalizedHost(rawHost) else { return }
        lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return }
            pruneLocked(currentGeneration: scope.networkGeneration, now: now)
            entries.removeValue(forKey: Key(scopeKey: scope.key, host: host))
        }
    }

    func isAvoided(
        host rawHost: String?,
        scope: PlaybackCDNRouteHealthScope = .current(),
        now: Date = Date()
    ) -> Bool {
        guard !scope.isUnknown, let host = Self.normalizedHost(rawHost) else { return false }
        return lock.withLock {
            guard scope.networkGeneration >= highestGeneration,
                  let entry = entries[Key(scopeKey: scope.key, host: host)]
            else { return false }
            return entry.scope == scope && entry.scope.networkGeneration == scope.networkGeneration && entry.expiresAt > now
        }
    }

    private func hosts(
        scope: PlaybackCDNRouteHealthScope,
        now: Date,
        where predicate: (Entry) -> Bool
    ) -> Set<String> {
        guard !scope.isUnknown else { return [] }
        return lock.withLock {
            guard scope.networkGeneration >= highestGeneration else { return [] }
            var result = Set<String>()
            for (key, entry) in entries
            where entry.scope == scope && entry.scope.networkGeneration == scope.networkGeneration
                && entry.expiresAt > now && predicate(entry) {
                result.insert(key.host)
            }
            return result
        }
    }

    func avoidedHosts(
        scope: PlaybackCDNRouteHealthScope = .current(),
        now: Date = Date()
    ) -> Set<String> {
        hosts(scope: scope, now: now) { _ in true }
    }

    func confirmedTransportFailedHosts(
        scope: PlaybackCDNRouteHealthScope = .current(),
        now: Date = Date()
    ) -> Set<String> {
        hosts(scope: scope, now: now) { $0.confirmedExpiresAt.map { $0 > now } ?? false }
    }

    func softAvoidedHosts(
        scope: PlaybackCDNRouteHealthScope = .current(),
        now: Date = Date()
    ) -> Set<String> {
        hosts(scope: scope, now: now) { !($0.confirmedExpiresAt.map { $0 > now } ?? false) }
    }

    func resetForTesting() {
        lock.withLock {
            entries.removeAll()
            highestGeneration = 0
        }
    }
}
