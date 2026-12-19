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
PATCHED_LIBMPV="${CILICILI_PATCHED_LIBMPV_IOS_ARM64:-}"
EXPECTED_PATCHED_LIBMPV_SHA="${CILICILI_PATCHED_LIBMPV_SHA256:-7354166de87ec848840dc3e0fa03f8a01342e3e8d523a95aad4ab223047a7a5a}"
STOCK_LIBMPV_SHA="8cf587d8fe2cf183a7613cf565e5a50429f3c504989b1fe9dbefa7e59bc08dea"
LIBMPV_RELATIVE_PATH="artifacts/mpvkit/Libmpv/Libmpv.xcframework/ios-arm64/Libmpv.framework/Libmpv"
SOURCE_PACKAGES_PATH="${CILICILI_SOURCE_PACKAGES_DIR:-$DERIVED_DATA_PATH/SourcePackages}"
PRIVATE_SOURCE_PACKAGES_DIR=""

mkdir -p "$EXPORT_DIR" "$LOG_DIR"

cleanup_private_source_packages() {
  if [[ -n "$PRIVATE_SOURCE_PACKAGES_DIR" && "$PRIVATE_SOURCE_PACKAGES_DIR" == /tmp/cilicili-source-packages.* ]]; then
    rm -rf -- "$PRIVATE_SOURCE_PACKAGES_DIR"
  fi
}
trap cleanup_private_source_packages EXIT HUP INT TERM

PRIVATE_SOURCE_PACKAGES_DIR="$(mktemp -d /tmp/cilicili-source-packages.XXXXXX)"

if [[ -f "$SOURCE_PACKAGES_PATH/$LIBMPV_RELATIVE_PATH" ]]; then
  SOURCE_STOCK_SHA="$(shasum -a 256 "$SOURCE_PACKAGES_PATH/$LIBMPV_RELATIVE_PATH" | awk '{print $1}')"
  if [[ "$SOURCE_STOCK_SHA" != "$STOCK_LIBMPV_SHA" ]]; then
    echo "ERROR: SourcePackages Libmpv is not pristine stock: $SOURCE_STOCK_SHA" >&2
    echo "Refusing to touch it. Provide a clean cache with CILICILI_SOURCE_PACKAGES_DIR." >&2
    exit 1
  fi
  if ! cp -cR "$SOURCE_PACKAGES_PATH/." "$PRIVATE_SOURCE_PACKAGES_DIR/" 2>/dev/null; then
    rm -rf -- "$PRIVATE_SOURCE_PACKAGES_DIR"
    mkdir -p "$PRIVATE_SOURCE_PACKAGES_DIR"
    cp -R "$SOURCE_PACKAGES_PATH/." "$PRIVATE_SOURCE_PACKAGES_DIR/"
  fi
else
  echo "Resolving Swift packages into private directory ..."
  if ! xcodebuild -resolvePackageDependencies \
      -project "$ROOT_DIR/bili.xcodeproj" \
      -scheme bili \
      -clonedSourcePackagesDirPath "$PRIVATE_SOURCE_PACKAGES_DIR" > "$LOG_PATH" 2>&1; then
    echo "Swift package resolution failed. Log: $LOG_PATH" >&2
    tail -120 "$LOG_PATH" >&2
    exit 1
  fi
fi
XCODE_PACKAGE_ARGS=(
  -clonedSourcePackagesDirPath "$PRIVATE_SOURCE_PACKAGES_DIR"
  -disableAutomaticPackageResolution
  -onlyUsePackageVersionsFromResolvedFile
  -skipPackageUpdates
)

PRIVATE_LIBMPV="$PRIVATE_SOURCE_PACKAGES_DIR/$LIBMPV_RELATIVE_PATH"
if [[ ! -f "$PRIVATE_LIBMPV" ]]; then
  echo "Resolved private Libmpv not found: $PRIVATE_LIBMPV" >&2
  exit 1
fi
PRIVATE_STOCK_SHA="$(shasum -a 256 "$PRIVATE_LIBMPV" | awk '{print $1}')"
if [[ "$PRIVATE_STOCK_SHA" != "$STOCK_LIBMPV_SHA" ]]; then
  echo "Private copy Libmpv is not pristine stock: $PRIVATE_STOCK_SHA" >&2
  exit 1
fi

EXTRA_XCODEBUILD_ARGS=(OTHER_LDFLAGS="-Wl,-force_load,$PRIVATE_LIBMPV")
if [[ -n "$PATCHED_LIBMPV" ]]; then
  if [[ ! -f "$PATCHED_LIBMPV" ]]; then
    echo "Patched Libmpv not found: $PATCHED_LIBMPV" >&2
    exit 1
  fi
  ACTUAL_LIBMPV_SHA="$(shasum -a 256 "$PATCHED_LIBMPV" | awk '{print $1}')"
  if [[ "$ACTUAL_LIBMPV_SHA" != "$EXPECTED_PATCHED_LIBMPV_SHA" ]]; then
    echo "Patched Libmpv SHA-256 mismatch: $ACTUAL_LIBMPV_SHA (expected $EXPECTED_PATCHED_LIBMPV_SHA)" >&2
    exit 1
  fi
  cp -f "$PATCHED_LIBMPV" "$PRIVATE_LIBMPV"
  EXTRA_XCODEBUILD_ARGS+=(SWIFT_ACTIVE_COMPILATION_CONDITIONS="CILICILI_MOLTENVK_NATIVE_RESIZE CILICILI_PATCHED_MPV")
  echo "Using patched Libmpv (${ACTUAL_LIBMPV_SHA:0:12}); playback-rate repair and native resize enabled"
else
  echo "Using verified stock MPVKit Libmpv; set CILICILI_PATCHED_LIBMPV_IOS_ARM64 to enable playback-rate repair and native resize"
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
    CODE_SIGN_IDENTITY="" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    AD_HOC_CODE_SIGNING_ALLOWED=YES \
    ENABLE_DEBUG_DYLIB=NO \
    "${XCODE_PACKAGE_ARGS[@]}" \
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
MAIN_EXECUTABLE_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_PATH/Info.plist")"
MAIN_EXECUTABLE="$APP_PATH/$MAIN_EXECUTABLE_NAME"
LINKED_SYMBOLS="$(/usr/bin/nm -gU "$MAIN_EXECUTABLE" | awk '{print $3}')"
if [[ -n "$PATCHED_LIBMPV" ]]; then
  for symbol in _cili_speed_cmd _cili_speed_gate _cili_route_revalidate; do
    if ! grep -qx "$symbol" <<< "$LINKED_SYMBOLS"; then
      echo "ERROR: Patched Libmpv symbol was not linked: $symbol" >&2
      exit 1
    fi
  done
else
  for symbol in _cili_speed_cmd _cili_speed_gate _cili_route_revalidate; do
    if grep -qx "$symbol" <<< "$LINKED_SYMBOLS"; then
      echo "ERROR: Stock build unexpectedly linked custom Libmpv symbol: $symbol" >&2
      exit 1
    fi
  done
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
