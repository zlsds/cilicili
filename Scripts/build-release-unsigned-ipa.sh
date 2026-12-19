#!/bin/zsh
set -euo pipefail

# Build a production Release IPA without signing it. The resulting archive is
# intended for a third-party sideloader that applies its own signature.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "${CILICILI_CACHE_LOCK_HELD:-}" != "${CILICILI_DERIVED_DATA_PATH:-}" || -z "${CILICILI_DERIVED_DATA_PATH:-}" ]]; then
  exec python3 "$ROOT_DIR/Scripts/build-cache.py" run -- zsh "$0" "$@"
fi
DERIVED_DATA_PATH="$CILICILI_DERIVED_DATA_PATH"
EXPORT_DIR="$ROOT_DIR/build/release-unsigned-ipa"
LOG_DIR="$ROOT_DIR/build/logs"
LOG_PATH="$LOG_DIR/release-unsigned-ipa.log"
IPA_PATH="$EXPORT_DIR/bili-release-unsigned.ipa"
BUNDLE_IDENTIFIER="${UNSIGNED_IPA_BUNDLE_IDENTIFIER:-com.rayc.cilicili}"
DISABLE_UPSTREAM_UPDATES="${CILICILI_DISABLE_UPSTREAM_UPDATES:-YES}"
PATCHED_LIBMPV="${CILICILI_PATCHED_LIBMPV_IOS_ARM64:-$HOME/Library/Application Support/CiliciliResign/vendor/Libmpv-ios-arm64}"
EXPECTED_LIBMPV_SHA="1dfcffa2a1e18ccb5e12ae76e52130746ebd788c17ce84769c3ae61d4651f12b"

mkdir -p "$EXPORT_DIR" "$LOG_DIR"

EXTRA_XCODEBUILD_ARGS=()
if [[ -f "$PATCHED_LIBMPV" ]]; then
  ACTUAL_LIBMPV_SHA="$(shasum -a 256 "$PATCHED_LIBMPV" | awk '{print $1}')"
  if [[ "$ACTUAL_LIBMPV_SHA" != "$EXPECTED_LIBMPV_SHA" ]]; then
    echo "ERROR: Patched Libmpv SHA-256 mismatch: $ACTUAL_LIBMPV_SHA (expected $EXPECTED_LIBMPV_SHA)" >&2
    exit 1
  fi
  DD_LIBMPV="$DERIVED_DATA_PATH/SourcePackages/artifacts/mpvkit/Libmpv/Libmpv.xcframework/ios-arm64/Libmpv.framework/Libmpv"
  if [[ ! -f "$DD_LIBMPV" ]]; then
    echo "Resolving Swift packages before injecting patched Libmpv ..."
    xcodebuild -resolvePackageDependencies \
      -project "$ROOT_DIR/bili.xcodeproj" \
      -scheme bili \
      -derivedDataPath "$DERIVED_DATA_PATH" > "$LOG_PATH" 2>&1
  fi
  if [[ -f "$DD_LIBMPV" ]]; then
    cp -f "$PATCHED_LIBMPV" "$DD_LIBMPV"
    EXTRA_XCODEBUILD_ARGS+=(SWIFT_ACTIVE_COMPILATION_CONDITIONS="CILICILI_MOLTENVK_NATIVE_RESIZE")
    echo "Injected verified patched Libmpv (${ACTUAL_LIBMPV_SHA:0:12}) with CILICILI_MOLTENVK_NATIVE_RESIZE"
  fi
fi

echo "Building Release (unsigned, device, bundle ID: $BUNDLE_IDENTIFIER) ..."
if ! xcodebuild build \
    -project "$ROOT_DIR/bili.xcodeproj" \
    -scheme bili \
    -configuration Release \
    -sdk iphoneos \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_IDENTIFIER" \
    CILICILI_DISABLE_UPSTREAM_UPDATES="$DISABLE_UPSTREAM_UPDATES" \
    CODE_SIGN_IDENTITY="" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    AD_HOC_CODE_SIGNING_ALLOWED=YES \
    ENABLE_DEBUG_DYLIB=NO \
    "${EXTRA_XCODEBUILD_ARGS[@]}" > "$LOG_PATH" 2>&1; then
  echo "Build failed. Log: $LOG_PATH" >&2
  tail -120 "$LOG_PATH" >&2
  exit 1
fi

APP_PATH="$DERIVED_DATA_PATH/Build/Products/Release-iphoneos/bili.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "Build succeeded but app bundle not found: $APP_PATH" >&2
  exit 1
fi

zsh "$ROOT_DIR/Scripts/remove-empty-frameworks.sh" "$APP_PATH"

echo "Packaging IPA ..."
PAYLOAD_DIR="$EXPORT_DIR/Payload"
rm -rf "$PAYLOAD_DIR" "$IPA_PATH"
mkdir -p "$PAYLOAD_DIR"
cp -R "$APP_PATH" "$PAYLOAD_DIR/"

(cd "$EXPORT_DIR" && zip -qry "$IPA_PATH" Payload)
rm -rf "$PAYLOAD_DIR"

python3 - "$APP_PATH/Info.plist" "$IPA_PATH" <<'PY'
import hashlib
import json
import os
import plistlib
import sys
from pathlib import Path

info_path, ipa_path = map(Path, sys.argv[1:])
with info_path.open("rb") as handle:
    info = plistlib.load(handle)
version = str(info["CFBundleShortVersionString"])
build = str(info["CFBundleVersion"])
bundle_id = str(info["CFBundleIdentifier"])
digest = hashlib.sha256(ipa_path.read_bytes()).hexdigest()
metadata = {"bundle_id": bundle_id, "version": version, "build": build, "sha256": digest,
            "commit": os.environ.get("GITHUB_SHA"), "signed": False}
ipa_path.with_suffix(".ipa.sha256").write_text(f"{digest}  {ipa_path.name}\n")
(ipa_path.parent / "build-info.json").write_text(json.dumps(metadata, indent=2) + "\n")
if output_path := os.environ.get("GITHUB_OUTPUT"):
    with open(output_path, "a") as handle:
        handle.write(f"bundle_id={bundle_id}\nversion={version}\nbuild={build}\n")
print(f"Packaged {bundle_id} version {version} build {build}; SHA-256 {digest}")
PY

echo "Unsigned Release IPA: $IPA_PATH"
echo "Build log: $LOG_PATH"
