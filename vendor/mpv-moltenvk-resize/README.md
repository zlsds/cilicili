# Patched iOS Libmpv Recipe

This directory contains the source patches used to add playback-rate audio/render synchronization and MoltenVK native drawable resize to libmpv on iOS. No binary is checked in.

## Pinned Inputs

- mpv `v0.42.0`: `b0841e8c4d156b8403dc1867c4cbd9011eb583f3`
- MPVKit `1.1.1`: `a92e5605ec66108cb9d11ec8e5d9165feba0b255`
- MPVKit `Libmpv` iOS artifact SHA-256: `9da9380696c7d348759e1b83d0b14aa82ed248669ce3c24a716841f8f6c2f817`
- Expected patched iOS arm64 `Libmpv` SHA-256 with the pinned toolchain: `29f719ebe50e675bb58901d08b329ba414dfab0aba4c6efbb4fbe7368680dbe4`

Apply the patches in this order to a clean mpv `v0.42.0` source tree:

1. `MPVKit-moltenvk-context.patch`
2. `mpv-v0.42.0-moltenvk-native-resize.patch`
3. `mpv-v0.42.0-moltenvk-vulkan-header.patch`
4. `mpv-v0.42.0-playback-rate-r4.patch`
5. `mpv-r4-to-fusion.patch`
6. `mpv-r4-to-fusion-tests.patch`

The new C sources carry their SPDX LGPL-2.1-or-later headers. The native-resize patch operates on `video/out/vulkan/context_moltenvk.m` after the MPVKit context patch adds that file to upstream mpv. `context_moltenvk.m` is the final patched file for review.

## Build on macOS

Requirements:

- macOS with Xcode `27.1` and the `iPhoneOS.sdk`
- Command Line Tools clang at `/Library/Developer/CommandLineTools/usr/bin/clang`
- A clean mpv `v0.42.0` source tree
- Resolved MPVKit `1.1.1` artifacts at `<DerivedData>/SourcePackages/artifacts/mpvkit`

Resolve the Swift packages first:

```sh
DD="$(python3 Scripts/build-cache.py path)"
xcodebuild -resolvePackageDependencies \
  -project bili.xcodeproj -scheme bili -derivedDataPath "$DD"
```

Then build the patched arm64 archive:

```sh
./vendor/mpv-moltenvk-resize/build-ios-libmpv.sh \
  /path/to/mpv-0.42.0 \
  "$DD/SourcePackages/artifacts/mpvkit" \
  /tmp/Libmpv-ios-arm64
```

The script copies the source tree to a temporary directory, applies all five patches, compiles the six changed audio/player objects, keeps the verified MPVKit MoltenVK object, and writes a thin arm64 static archive. The object target is `arm64-apple-ios15.0`; the app target remains iOS 26.1.

Inject the archive into an unsigned Release build:

```sh
CILICILI_PATCHED_LIBMPV_IOS_ARM64=/tmp/Libmpv-ios-arm64 \
CILICILI_PATCHED_LIBMPV_SHA256=29f719ebe50e675bb58901d08b329ba414dfab0aba4c6efbb4fbe7368680dbe4 \
Scripts/build-release-unsigned-ipa.sh
```

## Stock Fallback

Without `CILICILI_PATCHED_LIBMPV_IOS_ARM64`, `Scripts/build-release-unsigned-ipa.sh` uses the stock MPVKit `Libmpv` artifact and does not define `CILICILI_PATCHED_MPV` or `CILICILI_MOLTENVK_NATIVE_RESIZE`. In that mode the app builds with stock mpv speed handling and the legacy surface-resize path, and does not reference the custom C symbols.
