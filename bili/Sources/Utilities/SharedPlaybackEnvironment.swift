import Foundation
import Network
import os

nonisolated struct PlaybackEnvironment: Sendable {
    enum NetworkClass: String, Sendable, Equatable {
        case wifi, cellular, constrained, unknown
    }
    enum ThermalPressure: Int, Sendable, Equatable {
        case nominal, fair, elevated, critical
    }
    let networkClass: NetworkClass
    let isLowPowerModeEnabled, isThermallyConstrained: Bool
    let thermalPressure: ThermalPressure
    let isLowDataModeEnabled: Bool
    nonisolated init(
        networkClass: NetworkClass,
        isLowPowerModeEnabled: Bool,
        isThermallyConstrained: Bool,
        thermalPressure: ThermalPressure,
        isLowDataModeEnabled: Bool = false
    ) {
        self.networkClass = networkClass
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.isThermallyConstrained = isThermallyConstrained
        self.thermalPressure = thermalPressure
        self.isLowDataModeEnabled = isLowDataModeEnabled || networkClass == .constrained
    }
    nonisolated static var current: PlaybackEnvironment {
        let pressure: ThermalPressure =
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: .nominal
            case .fair: .fair
            case .serious: .elevated
            case .critical: .critical
            @unknown default: .nominal
            }
        let networkFlags = NetworkPathSnapshot.shared.currentEnvironmentFlags
        return PlaybackEnvironment(networkClass: networkFlags.networkClass,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            isThermallyConstrained: pressure.rawValue >= ThermalPressure.elevated.rawValue,
            thermalPressure: pressure,
            isLowDataModeEnabled: networkFlags.isLowDataModeEnabled)
    }
    nonisolated var isThermallyElevated: Bool { thermalPressure.rawValue >= ThermalPressure.fair.rawValue }
    nonisolated var shouldPreferConservativePlayback: Bool {
        isLowPowerModeEnabled || isThermallyConstrained || isLowDataModeEnabled || networkClass == .cellular || networkClass == .constrained
    }
    nonisolated var preferredForwardBufferDuration: TimeInterval {
        switch networkClass {
        case .cellular, .constrained: 0.45
        case .wifi: shouldPreferConservativePlayback ? 0.55 : 1.15
        case .unknown: shouldPreferConservativePlayback ? 0.55 : 0.9
        }
    }
    nonisolated var separatedTrackForwardBufferDuration: TimeInterval {
        switch networkClass {
        case .cellular, .constrained: 0.6
        case .wifi: shouldPreferConservativePlayback ? 0.75 : 1.35
        case .unknown: shouldPreferConservativePlayback ? 0.75 : 1.0
        }
    }
    nonisolated var startupForwardBufferDuration: TimeInterval {
        switch networkClass {
        case .wifi: shouldPreferConservativePlayback ? 0.10 : 0.06
        case .unknown: shouldPreferConservativePlayback ? 0.12 : 0.08
        case .cellular, .constrained: 0.14
        }
    }
    nonisolated var highRateForwardBufferDuration: TimeInterval { shouldPreferConservativePlayback ? 2.0 : 3.2 }
    nonisolated var maxBufferDuration: TimeInterval { shouldPreferConservativePlayback ? 3.2 : 5.0 }
    nonisolated var preferredPlayURLStartupGrace: UInt64 {
        switch networkClass {
        case .wifi: 180_000_000
        case .unknown: 140_000_000
        case .cellular, .constrained: 80_000_000
        }
    }
    nonisolated var preferredCloudHistoryStartupGrace: UInt64 {
        switch networkClass {
        case .wifi: 45_000_000
        case .unknown: 40_000_000
        case .cellular, .constrained: 35_000_000
        }
    }
    nonisolated var diagnosticSummary: String {
        let networkTitle =
            switch networkClass {
            case .wifi: "Wi-Fi"
            case .cellular: "蜂窝网络"
            case .constrained: "受限网络"
            case .unknown: "未知网络"
            }
        var parts = [networkTitle]
        if isLowPowerModeEnabled { parts.append("省电") }
        if isThermallyConstrained { parts.append("温控") } else if isThermallyElevated { parts.append("温热") }
        if shouldPreferConservativePlayback { parts.append("保守") }
        return parts.joined(separator: " · ")
    }
}

/// AVPlayer's preferred forward duration is advisory, not retention/seek
/// control. Keep startup/VOD and conservative network/resource policies intact.
/// The existing wifi class includes unconstrained Wi-Fi and wired paths.
nonisolated enum LiveHLSSteadyBufferPolicy {
    static let wifiTarget:TimeInterval=3

    // Item authority is required for both a live increase and a later
    // environment-driven restoration. Never treat missing item proof as a
    // missing (but otherwise valid) seekable window.
    static func canUpdate(isLiveHLS: Bool, hasPresentedFirstFrame: Bool,
                          isCurrentItemReady: Bool, isStartupFastStartActive: Bool,
                          isStandbyPrewarm: Bool) -> Bool {
        isLiveHLS && hasPresentedFirstFrame && isCurrentItemReady
            && !isStartupFastStartActive && !isStandbyPrewarm
    }

    static func admits(isLiveHLS: Bool, hasPresentedFirstFrame: Bool, isCurrentItemReady: Bool,
                       isStartupFastStartActive: Bool, isStandbyPrewarm: Bool,
                       environment: PlaybackEnvironment) -> Bool {
        canUpdate(isLiveHLS: isLiveHLS, hasPresentedFirstFrame: hasPresentedFirstFrame,
                  isCurrentItemReady: isCurrentItemReady, isStartupFastStartActive: isStartupFastStartActive,
                  isStandbyPrewarm: isStandbyPrewarm)
            && environment.networkClass == .wifi && !environment.shouldPreferConservativePlayback
    }

    /// A single finite seekable window containing the current item time
    /// can cap an increase by its total span. Do not use end-current:
    /// live AVPlayer may already report a zero edge gap while buffering
    /// newly arriving segments. An absent/ambiguous range is not a zero limit.
    static func trustworthyWindowSpan(start:TimeInterval,end:TimeInterval,current:TimeInterval)->TimeInterval? {
        guard start.isFinite,end.isFinite,current.isFinite,end>start,
              current>=start-0.10,current<=end+0.10 else{return nil}
        let span=end-start
        return span.isFinite && span>0 ? span:nil
    }

    static func target(base: TimeInterval, isLiveHLS: Bool, hasPresentedFirstFrame: Bool,
                       isCurrentItemReady: Bool, isStartupFastStartActive: Bool, isStandbyPrewarm: Bool,
                       environment: PlaybackEnvironment, seekableWindowSpan: TimeInterval? = nil) -> TimeInterval {
        guard admits(isLiveHLS: isLiveHLS, hasPresentedFirstFrame: hasPresentedFirstFrame,
                     isCurrentItemReady: isCurrentItemReady, isStartupFastStartActive: isStartupFastStartActive,
                     isStandbyPrewarm: isStandbyPrewarm, environment: environment)
        else { return base }
        let cap=seekableWindowSpan.flatMap{$0.isFinite && $0>0 ? $0:nil} ?? wifiTarget
        // Never lower the existing policy, including an independently larger target.
        return max(base,min(wifiTarget,cap))
    }
}

// Debug-only arms for the current, already-playing VOD item. This is an
// AVPlayer preference estimated from advertised bandwidth, not a cache quota.
nonisolated enum PiPCurrentForwardBufferExperiment: Int, Sendable {
    case off = 0
    case seconds20 = 20
    case seconds40 = 40
    case seconds60 = 60

    static let defaultsKey = "debug.pipCurrentForwardBufferSeconds"
    static let nominalByteBudget = 64.0 * 1024 * 1024

    static func stored() -> Self? {
        #if DEBUG
            // Explicit 0 is the instrumented control arm. No key = no experiment.
            guard UserDefaults.standard.object(forKey: defaultsKey) != nil else { return nil }
            return Self(rawValue: UserDefaults.standard.integer(forKey: defaultsKey))
        #else
            return nil
        #endif
    }

    static func admits(environment: PlaybackEnvironment, isEligibleActivePiP: Bool,
                       advertisedAudioVideoBitsPerSecond: Double?) -> Bool {
        isEligibleActivePiP && environment.networkClass == .cellular
            && !environment.isLowDataModeEnabled && !environment.isLowPowerModeEnabled
            && !environment.isThermallyElevated && !environment.isThermallyConstrained
            && (advertisedAudioVideoBitsPerSecond.map { $0.isFinite && $0 > 0 } ?? false)
    }

    func target(
        base: TimeInterval, environment: PlaybackEnvironment,
        isEligibleActivePiP: Bool, advertisedAudioVideoBitsPerSecond: Double?
    ) -> TimeInterval {
        guard self != .off, Self.admits(environment: environment, isEligibleActivePiP: isEligibleActivePiP,
                                        advertisedAudioVideoBitsPerSecond: advertisedAudioVideoBitsPerSecond),
              let bitrate = advertisedAudioVideoBitsPerSecond
        else { return base }
        let estimatedSeconds = Self.nominalByteBudget * 8 / bitrate
        return max(base, min(Double(rawValue), estimatedSeconds))
    }
}

extension PlaybackEnvironment.NetworkClass {
    nonisolated var performanceSampleKey: String { rawValue }
}

final class NetworkPathSnapshot: @unchecked Sendable {
    nonisolated static let shared = NetworkPathSnapshot()
    nonisolated private let monitor = NWPathMonitor()
    nonisolated private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    nonisolated private let cellularMonitor = NWPathMonitor(requiredInterfaceType: .cellular)
    nonisolated private let wiredMonitor = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
    nonisolated private let queue = DispatchQueue(label: "cc.bili.network-path")
    nonisolated private let lock = NSLock()
    nonisolated(unsafe) private var cachedClass: PlaybackEnvironment.NetworkClass = .unknown
    nonisolated(unsafe) private var cachedUsesCellular = false
    nonisolated(unsafe) private var cachedNetworkUnavailable: Bool?
    nonisolated(unsafe) private var cachedPathStatus: String = "unknown"
    nonisolated(unsafe) private var cachedNetworkGeneration: UInt64 = 0
    nonisolated(unsafe) private var cachedInterfaceNames: [String]?
    nonisolated(unsafe) private var cachedIsExpensive: Bool?
    nonisolated(unsafe) private var cachedIsConstrained: Bool?
    nonisolated(unsafe) private var primaryUnavailable: Bool?
    nonisolated(unsafe) private var primaryHasPhysicalInterface = false
    nonisolated(unsafe) private var physicalUnavailable: [String: Bool] = [:]
    #if DEBUG
        nonisolated(unsafe) private var cachedDiagnosticsFlags: (isConstrained: Bool, isExpensive: Bool)?
        nonisolated var recoveryDiagnosticsFlags: (isConstrained: Bool, isExpensive: Bool)? {
            lock.withLock { cachedDiagnosticsFlags }
        }
    #endif
    nonisolated private init() {
        monitor.pathUpdateHandler = { [weak self] path in self?.update(path) }
        monitor.start(queue: queue)
        startPhysicalMonitor(wifiMonitor, name: "wifi")
        startPhysicalMonitor(cellularMonitor, name: "cellular")
        startPhysicalMonitor(wiredMonitor, name: "wired")
    }
    nonisolated var currentNetworkClass: PlaybackEnvironment.NetworkClass { lock.withLock { cachedClass } }
    nonisolated var currentEnvironmentFlags: (networkClass: PlaybackEnvironment.NetworkClass, isLowDataModeEnabled: Bool) {
        lock.withLock { (cachedClass, cachedIsConstrained == true) }
    }
    nonisolated var usesCellular: Bool { lock.withLock { cachedUsesCellular } }
    nonisolated var isLowDataModeEnabled: Bool { lock.withLock { cachedIsConstrained == true } }
    nonisolated var networkUnavailable: Bool? { lock.withLock { cachedNetworkUnavailable } }
    // Only a known, satisfied non-metered Wi-Fi/wired class; no inference
    // from missing flags or a VPN's ambiguous startup path.
    nonisolated var isVerifiedUnmeteredWiFi:Bool {
        lock.withLock {
            cachedClass == .wifi && !cachedUsesCellular && cachedNetworkUnavailable == false &&
                cachedIsExpensive == false && cachedIsConstrained == false
        }
    }
    nonisolated var diagnosticPathStatus: String { lock.withLock { cachedPathStatus } }
    nonisolated var networkGeneration: UInt64 { lock.withLock { cachedNetworkGeneration } }
    nonisolated var diagnosticConnectivityEvidence: String {
        lock.withLock {
            "primaryHasPhysicalInterface=\(primaryHasPhysicalInterface) "
                + ["wifi", "cellular", "wired"].map { name in
                    "\(name)=\(physicalUnavailable[name].map { $0 ? "unsatisfied" : "notUnsatisfied" } ?? "unknown")"
                }.joined(separator: " ")
        }
    }
    nonisolated private func resolvedUnavailable() -> Bool? {
        PlaybackConnectivityPolicy.isUnavailable(primary: primaryUnavailable,
            primaryHasPhysicalInterface: primaryHasPhysicalInterface, wifi: physicalUnavailable["wifi"],
            cellular: physicalUnavailable["cellular"], wired: physicalUnavailable["wired"])
    }
    nonisolated private func startPhysicalMonitor(_ monitor: NWPathMonitor, name: String) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let changed = self.lock.withLock {
                self.physicalUnavailable[name] = path.status == .unsatisfied
                let resolved = self.resolvedUnavailable()
                let changed = self.cachedNetworkUnavailable != resolved
                self.cachedNetworkUnavailable = resolved
                return changed
            }
            if changed {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .biliPlaybackConnectivityDidChange, object: self)
                }
            }
        }
        monitor.start(queue: queue)
    }
    nonisolated private func update(_ path: NWPath) {
        let usesCellular = path.usesInterfaceType(.cellular)
        let value: PlaybackEnvironment.NetworkClass =
            if path.isConstrained {
                .constrained
            } else if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) {
                .wifi
            } else if usesCellular {
                .cellular
            } else { .unknown }
        let pathStatus =
            switch path.status {
            case .satisfied: "satisfied"
            case .unsatisfied: "unsatisfied"
            case .requiresConnection: "requiresConnection"
            @unknown default: "unknown"
            }
        let interfaceNames = path.availableInterfaces.map(\.name).sorted()
        let isExpensive = path.isExpensive
        let isConstrained = path.isConstrained
        let (didChange, connectivityChanged) = lock.withLock {
            let previousPrimaryUnavailable = primaryUnavailable
            let previousPathStatus = cachedPathStatus
            cachedPathStatus = pathStatus
            primaryHasPhysicalInterface = path.availableInterfaces.contains {
                $0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet
            }
            primaryUnavailable = path.status == .unsatisfied
            let resolved = resolvedUnavailable()
            let connectivityChanged = cachedNetworkUnavailable != resolved
            cachedNetworkUnavailable = resolved
            #if DEBUG
                cachedDiagnosticsFlags = (isConstrained, isExpensive)
            #endif
            let hasObservedInitialPath = cachedInterfaceNames != nil
            let recoveredFromUnsatisfied =
                ((previousPrimaryUnavailable == true) || (previousPathStatus == "requiresConnection"))
                && (path.status == .satisfied)
            let interfacesChanged =
                path.status == .satisfied && hasObservedInitialPath && cachedInterfaceNames != interfaceNames
            let flagsChanged =
                (cachedIsExpensive != nil && cachedIsExpensive != isExpensive)
                || (cachedIsConstrained != nil && cachedIsConstrained != isConstrained)
            let classChanged = hasObservedInitialPath && cachedClass != .unknown && cachedClass != value
            let cellularChanged = hasObservedInitialPath && cachedClass != .unknown && cachedUsesCellular != usesCellular
            let didChange =
                classChanged || cellularChanged || interfacesChanged || flagsChanged
                || recoveredFromUnsatisfied
            cachedClass = value
            cachedUsesCellular = usesCellular
            cachedInterfaceNames = interfaceNames
            cachedIsExpensive = isExpensive
            cachedIsConstrained = isConstrained
            if didChange { cachedNetworkGeneration &+= 1 }
            return (didChange, connectivityChanged)
        }
        if connectivityChanged {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .biliPlaybackConnectivityDidChange, object: self)
            }
        }
        if didChange {
            DispatchQueue.main.async {
                #if os(iOS)

                StageOneBaselineMetricsStore.shared.recordNetworkRawChange()
                #endif

                NotificationCenter.default.post(name: .biliPlaybackNetworkClassDidChange, object: self)
            }
        }
    }
}

extension Notification.Name {
    static let biliPlaybackNetworkClassDidChange = Notification.Name("cc.bili.playbackNetworkClassDidChange")
    static let biliPlaybackConnectivityDidChange = Notification.Name("cc.bili.playbackConnectivityDidChange")
}

nonisolated enum PlaybackConnectivityPolicy {
    static func isUnavailable(primary: Bool?, primaryHasPhysicalInterface: Bool = false, wifi: Bool?, cellular: Bool?,
        wired: Bool?) -> Bool? {
        if primary == true { return true }
        if !primaryHasPhysicalInterface && wifi == true && cellular == true && wired == true { return true }
        return primary
    }
}

nonisolated enum CellularBiliTrafficCompatibility {
    enum HostClassification: String, Equatable, Sendable {
        case bili, external, unknown
        var diagnosticTitle: String {
            switch self {
            case .bili: "B站域名"
            case .external: "外部域名"
            case .unknown: "未知"
            }
        }
    }
    struct RuntimeState: Equatable, Sendable {
        let isCellularNetwork: Bool
        static let inactive = RuntimeState(isCellularNetwork: false)
        var isActive: Bool { isCellularNetwork }
        var diagnosticSummary: String { isActive ? "cellularBiliDomainsFirst" : "originalOrder" }
        var userFacingStatus: String { isActive ? "蜂窝网络：优先 B 站域名" : "Wi-Fi/其他网络：保持原线路排序" }
    }
    static var currentState: RuntimeState { RuntimeState(isCellularNetwork: NetworkPathSnapshot.shared.usesCellular) }
    private static let approvedBiliDomains = ["bilibili.com", "bilivideo.com", "bilivideo.cn", "bilivideo.net",
        "acgvideo.com", "acgvideo.cn"]
    static func classify(host: String?) -> HostClassification {
        guard let raw = host?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased(), !raw.isEmpty
        else { return .unknown }
        return approvedBiliDomains.contains { raw == $0 || raw.hasSuffix(".\($0)") } ? .bili : .external
    }
    static func prioritizedURLs(_ urls: [URL], isCellularNetwork: Bool) -> [URL] {
        guard isCellularNetwork else { return urls }
        let biliURLs = urls.filter { classify(host: $0.host) == .bili }
        return biliURLs.isEmpty ? urls : biliURLs + urls.filter { classify(host: $0.host) != .bili }
    }
    static func prioritizedURLsForCurrentEnvironment(_ urls: [URL]) -> [URL] {
        prioritizedURLs(urls, isCellularNetwork: currentState.isCellularNetwork)
    }
    static func sourceHostSummary(videoHost: String?, audioHost: String?) -> String {
        "video=\(classify(host: videoHost).diagnosticTitle) audio=\(classify(host: audioHost).diagnosticTitle)"
    }
    static func hasExternalMediaHost(videoHost: String?, audioHost: String?) -> Bool {
        [videoHost, audioHost].contains { classify(host: $0) == .external }
    }
}

nonisolated final class BiliStandardUserDefaultsVersion: @unchecked Sendable {
    static let shared = BiliStandardUserDefaultsVersion()
    private let versionLock = OSAllocatedUnfairLock<UInt64>(initialState: 1)
    private var observer: NSObjectProtocol?
    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: nil
        ) { [weak self] _ in
            self?.bump()
        }
    }
    var current: UInt64 { versionLock.withLock { $0 } }
    func bump() { versionLock.withLock { $0 &+= 1 } }
}
