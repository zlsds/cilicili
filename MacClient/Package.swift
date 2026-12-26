// swift-tools-version: 6.2
import PackageDescription
import Foundation
// Default CLI-only build is dependency-free. Explicit native build uses the
// exact resolved iOS dependency commit and can use Xcode's existing cache.
let native = ProcessInfo.processInfo.environment["CILI_MAC_ENABLE_MPV"] == "1"
let dependencies: [Package.Dependency] = native ? [.package(url: "https://github.com/mpvkit/MPVKit.git", exact:"1.1.1")] : []
let products: [Target.Dependency] = native ? [.product(name:"MPVKit",package:"MPVKit")] : []
// Explicitly stamp LC_BUILD_VERSION.sdk = 27.3 (matching MacOSX27.3.sdk) so macOS 26/27
// activates native Liquid Glass window/toolbar/control chrome while preserving minos 15.0.
let macSDKLinkerSettings: [LinkerSetting] = [
    .unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "15.0", "-Xlinker", "27.3"])
]
// Keep Swift 5 language mode for now; Swift 6 concurrency migration is tracked separately.
// Opt-in only after the MPVKit macOS Libmpv slice is replaced by the patched
// nonref-equiv-v2 archive; with stock MPVKit this flag fails at link time on `_cili_*`.
let patchedLibmpv = native && ProcessInfo.processInfo.environment["CILI_MAC_PATCHED_LIBMPV"] == "1"
let macSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v5)
] + (patchedLibmpv ? [.define("CILICILI_HAS_PATCHED_LIBMPV")] : [])
var executableProducts:[Product]=[.executable(name:"CiliciliMac",targets:["CiliciliMac"])]
var targets:[Target]=[
    .executableTarget(
        name:"CiliciliMac",
        dependencies:products,
        swiftSettings:macSwiftSettings,
        linkerSettings:macSDKLinkerSettings
    ),
    .testTarget(
        name:"CiliciliMacTests",
        dependencies:["CiliciliMac"],
        swiftSettings:macSwiftSettings
    )
]
if native {
    executableProducts.append(.executable(name:"CiliMPVBench",targets:["CiliMPVBench"]))
    targets.append(
        .executableTarget(
            name:"CiliMPVBench",
            dependencies:products,
            path:"Benchmarks",
            swiftSettings:macSwiftSettings,
            linkerSettings:macSDKLinkerSettings
        )
    )
}
let package = Package(name:"CiliciliMac",platforms:[.macOS(.v15)],products:executableProducts,dependencies:dependencies,targets:targets)
