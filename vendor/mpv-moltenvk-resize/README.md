# Patched iOS Libmpv Recipe

This directory contains the source patches used to add playback-rate audio/render synchronization and MoltenVK native drawable resize to libmpv on iOS. No binary is checked in.

## Pinned Inputs

- mpv `v0.42.0`: `b0841e8c4d156b8403dc1867c4cbd9011eb583f3`
- MPVKit `1.1.1`: `a92e5605ec66108cb9d11ec8e5d9165feba0b255`
- MPVKit `1.1.1` `Libmpv.xcframework.zip` SHA-256: `260b538f948e077afc1516b44ae3a4849651ceb4ee501392c54108b748398305`
- Pristine MPVKit `1.1.1` iOS arm64 `Libmpv` SHA-256: `8cf587d8fe2cf183a7613cf565e5a50429f3c504989b1fe9dbefa7e59bc08dea`
- Reproducible patched iOS arm64 `Libmpv` SHA-256 with the pinned toolchain: `7354166de87ec848840dc3e0fa03f8a01342e3e8d523a95aad4ab223047a7a5a`
- Vulkan-Headers `v1.4.328`: `9a0f3099c8a9607a7c0f3127d8abfdc19a93e8c5`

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
- Xcode toolchain clang at `/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang`
- A clean mpv `v0.42.0` source tree
- Resolved MPVKit `1.1.1` artifacts at `<DerivedData>/SourcePackages`, or a clean cache passed through `CILICILI_SOURCE_PACKAGES_DIR`
- Khronos Vulkan-Headers `v1.4.328` source tree passed through `CILICILI_VULKAN_HEADERS_DIR`

Resolve the Swift packages first:

```sh
DD="$(python3 Scripts/build-cache.py path)"
xcodebuild -resolvePackageDependencies \
  -project bili.xcodeproj -scheme bili -derivedDataPath "$DD"
git clone --depth 1 --branch v0.42.0 https://github.com/mpv-player/mpv /tmp/mpv-0.42.0
git clone --depth 1 --branch v1.4.328 https://github.com/KhronosGroup/Vulkan-Headers /tmp/Vulkan-Headers-1.4.328
```

Then build the patched arm64 archive:

```sh
CILICILI_VULKAN_HEADERS_DIR=/tmp/Vulkan-Headers-1.4.328 \
./vendor/mpv-moltenvk-resize/build-ios-libmpv.sh \
  /tmp/mpv-0.42.0 \
  "$DD/SourcePackages/artifacts/mpvkit" \
  /tmp/Libmpv-ios-arm64
```

The script copies the source tree to a temporary directory, applies all six patches, compiles the six changed audio/player objects and the patched `context_moltenvk.m`, keeps the other 220 objects from pristine MPVKit `Libmpv` after verifying the stock object hash, and writes a thin arm64 static archive. The object target is `arm64-apple-ios15.0` for the audio/player objects and `arm64-apple-ios26.1` for the MoltenVK context object; the app target remains iOS 26.1. Two builds produce the same archive hash. A resolved cache whose `Libmpv` is not the pristine MPVKit hash fails the build; use an unmodified package resolution rather than editing that cache.

Inject the archive into an unsigned Release build:

```sh
CILICILI_PATCHED_LIBMPV_IOS_ARM64=/tmp/Libmpv-ios-arm64 \
Scripts/build-release-unsigned-ipa.sh
```

The packaging script holds the normal repository build lock while it works. It verifies that the source cache contains the pristine stock `Libmpv` hash, copies that cache to a private temporary directory with an APFS clone (or a regular copy on filesystems without clone support), and injects the patched archive only into the private copy. The temporary directory is removed on exit, so the source cache and future stock builds cannot receive the patched archive. A cache whose `Libmpv` hash is already unexpected fails closed; set `CILICILI_SOURCE_PACKAGES_DIR` to a clean cache rather than editing the contaminated one. If no package cache exists yet, package resolution runs into the private directory. The app link explicitly force-loads the private archive, so Xcode cannot silently reuse a previously cached `Build/Products/Libmpv.framework`. After linking, the script verifies that the app binary contains `_cili_speed_cmd`, `_cili_speed_gate`, and `_cili_route_revalidate`.

## Stock Fallback

Without `CILICILI_PATCHED_LIBMPV_IOS_ARM64`, `Scripts/build-release-unsigned-ipa.sh` force-loads the verified pristine stock MPVKit `Libmpv` from the same private cache copy and does not define `CILICILI_PATCHED_MPV` or `CILICILI_MOLTENVK_NATIVE_RESIZE`. In that mode the app builds with stock mpv speed handling and the legacy surface-resize path. The script also fails the build if any of the three custom C symbols appears in the linked app binary.
