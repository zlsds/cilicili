import Foundation

/// One MPV demux buffering policy for all native adapters. This is not an
/// AVPlayer forward-buffer target, and does not claim the two decoder caches
/// contain the same media bytes.
nonisolated struct MPVDemuxerBufferConfiguration:Equatable,Sendable {
    let maxBytes:Int
    let maxBackBytes:Int
    let cacheSecs:Int
    let hysteresisSecs:Int
    init(maxBytes:Int,maxBackBytes:Int,cacheSecs:Int,hysteresisSecs:Int?=nil) {
        self.maxBytes=maxBytes;self.maxBackBytes=maxBackBytes;self.cacheSecs=cacheSecs
        self.hysteresisSecs=hysteresisSecs ?? MPVDemuxerBufferPolicy.hysteresisSecs(cacheSecs:cacheSecs)
    }
}

nonisolated enum MPVDemuxerBufferPolicy {
    private static let mobileNormal=MPVDemuxerBufferConfiguration(maxBytes:67_108_864,maxBackBytes:16_777_216,cacheSecs:20)
    private static let mobileConservative=MPVDemuxerBufferConfiguration(maxBytes:29_360_128,maxBackBytes:8_388_608,cacheSecs:12)
    enum ResourceProfile:Equatable,Sendable {
        /// Mac previously left these options untouched. Keep the actual
        /// installed libmpv's defaults, rather than guessing its numbers.
        case nativeDefaults
        case managed(normal:MPVDemuxerBufferConfiguration)
        static let mobile=Self.managed(normal:MPVDemuxerBufferPolicy.mobileNormal)
    }
    struct RateTarget:Equatable,Sendable {
        let cacheSecs:Int
        let hysteresisSecs:Int
    }
    static func cacheSecs(baseSecs:Int,playbackRate:Double,prefersConservativePlayback:Bool)->Int {
        let clampedBase=max(1,baseSecs),cap=prefersConservativePlayback ? 30:60
        let effectiveRate=playbackRate.isFinite ? max(1.0,playbackRate):1.0
        // Clamp before converting to Int, including extreme finite rates.
        return Int(min(Double(cap),max(Double(clampedBase),Double(clampedBase)*effectiveRate)).rounded())
    }
    static func hysteresisSecs(cacheSecs:Int)->Int {max(4,Int((Double(cacheSecs)/1.5).rounded()))}
    static func configuration(prefersConservativePlayback:Bool)->MPVDemuxerBufferConfiguration {
        // Existing iPhone/iPad profile remains identical.
        prefersConservativePlayback ? mobileConservative:mobileNormal
    }
    static func configuration(profile:ResourceProfile,prefersConservativePlayback:Bool)->MPVDemuxerBufferConfiguration? {
        guard case .managed(let normal)=profile else{return nil}
        return prefersConservativePlayback ? configuration(prefersConservativePlayback:true):normal
    }
    static func startupOptions(configuration:MPVDemuxerBufferConfiguration?)->[(String,String)] {
        guard let configuration else{return []}
        return [("cache","yes"),("demuxer-max-bytes",String(configuration.maxBytes)),
            ("demuxer-max-back-bytes",String(configuration.maxBackBytes)),("cache-secs",String(configuration.cacheSecs)),
            ("demuxer-hysteresis-secs",String(configuration.hysteresisSecs))]
    }
    static func rateTarget(profile:ResourceProfile,playbackRate:Double,prefersConservativePlayback:Bool)->RateTarget? {
        guard let base=configuration(profile:profile,prefersConservativePlayback:prefersConservativePlayback) else{return nil}
        let seconds=cacheSecs(baseSecs:base.cacheSecs,playbackRate:playbackRate,prefersConservativePlayback:prefersConservativePlayback)
        return .init(cacheSecs:seconds,hysteresisSecs:hysteresisSecs(cacheSecs:seconds))
    }
    /// Explicit resource knob for the desktop experiment; the same algorithm
    /// and the exact existing conservative profile always apply. Bounds are
    /// ceilings for opt-in experimentation, not a claimed measured optimum.
    static func desktopManagedProfile(normalMaxMiB:Int?=nil,normalBackMiB:Int?=nil,normalSeconds:Int?=nil)->ResourceProfile {
        let baseMiB=mobileNormal.maxBytes/1_048_576,backMiB=mobileNormal.maxBackBytes/1_048_576
        return .managed(normal:.init(maxBytes:min(128,max(baseMiB,normalMaxMiB ?? baseMiB))*1_048_576,
            maxBackBytes:min(32,max(backMiB,normalBackMiB ?? backMiB))*1_048_576,
            cacheSecs:min(60,max(mobileNormal.cacheSecs,normalSeconds ?? mobileNormal.cacheSecs))))
    }
    static func macResourceProfile(isLocal:Bool,defaults:UserDefaults = .standard)->ResourceProfile {
        #if DEBUG
        guard !isLocal,defaults.bool(forKey:"experimentalMacManagedDemuxerBuffer") else{return .nativeDefaults}
        func value(_ key:String)->Int? {defaults.object(forKey:key)==nil ? nil:defaults.integer(forKey:key)}
        return desktopManagedProfile(normalMaxMiB:value("experimentalMacDemuxerMaxMiB"),
            normalBackMiB:value("experimentalMacDemuxerBackMiB"),normalSeconds:value("experimentalMacDemuxerSeconds"))
        #else
        return .nativeDefaults
        #endif
    }
}
