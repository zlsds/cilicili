# Patched iOS Libmpv (MoltenVK Native Resize)

本目录保存 `mpv v0.42.0` 的 MoltenVK 原生 resize 补丁源码（`mpv-v0.42.0-moltenvk-native-resize.patch` 与 `context_moltenvk.m`），供 `bili` 在 `CILICILI_MOLTENVK_NATIVE_RESIZE` 编译条件下链接 `_moltenvk_update_size`。

- 冻结 iOS `arm64` 二进制持久化位置：`~/Library/Application Support/CiliciliResign/vendor/Libmpv-ios-arm64`
- 预期 SHA-256：`29f719ebe50e675bb58901d08b329ba414dfab0aba4c6efbb4fbe7368680dbe4`
- `Scripts/build-release-unsigned-ipa.sh` 在构建 Release 无签名包时会自动校验该 SHA-256 并注入到共享 `DerivedData/SourcePackages/artifacts/mpvkit/Libmpv/Libmpv.xcframework/ios-arm64/Libmpv.framework/Libmpv`，同时开启 `SWIFT_ACTIVE_COMPILATION_CONDITIONS=CILICILI_MOLTENVK_NATIVE_RESIZE`。
