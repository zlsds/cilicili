#!/bin/zsh
set -euo pipefail

# Build a production Release IPA without signing it. The resulting archive is
# intended for a third-party sideloader that applies its own signature.
#
# Safety guards:
# - Uses isolated SourcePackages-release cache so patched Libmpv never pollutes
#   stock/Debug SourcePackages.
# - Mutates/strips empty frameworks inside staging Payload copy, NOT DerivedData.
# - Coordinates global lock across Cilicili & OSS via Scripts/build-cache.py.
# - Supports --dry-run to inspect cache key, disk floor, Libmpv SHA, and commands.

TOOL_ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ROOT_DIR="${CILICILI_PROJECT_ROOT:-$TOOL_ROOT_DIR}"
DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
  shift
fi

BUNDLE_IDENTIFIER="${UNSIGNED_IPA_BUNDLE_IDENTIFIER:-com.rayc.cilicili}"
DISABLE_UPSTREAM_UPDATES="${CILICILI_DISABLE_UPSTREAM_UPDATES:-YES}"
PATCHED_LIBMPV="${CILICILI_PATCHED_LIBMPV_IOS_ARM64:-$HOME/Library/Application Support/CiliciliResign/vendor/Libmpv-ios-arm64}"
EXPECTED_LIBMPV_SHA="1dfcffa2a1e18ccb5e12ae76e52130746ebd788c17ce84769c3ae61d4651f12b"
SOURCE_PACKAGES_DIR="${CILICILI_RELEASE_SOURCE_PACKAGES:-$(python3 "$TOOL_ROOT_DIR/Scripts/build-cache.py" release-source-packages)}"
PACKAGE_RESOLVED_PATH="${CILICILI_PACKAGE_RESOLVED:-$ROOT_DIR/bili.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved}"
if [[ ! -f "$PACKAGE_RESOLVED_PATH" && -f "$TOOL_ROOT_DIR/bili.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" ]]; then
  PACKAGE_RESOLVED_PATH="$TOOL_ROOT_DIR/bili.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
fi
if [[ -n "${GITHUB_SHA:-}" ]]; then
  COMMIT_SHA="$GITHUB_SHA"
elif [[ -d "$ROOT_DIR/.git" || -f "$ROOT_DIR/.git" ]]; then
  COMMIT_SHA="$(git -C "$ROOT_DIR" rev-parse HEAD)"
elif [[ "$DRY_RUN" == "1" ]]; then
  COMMIT_SHA="dry-run-unresolved"
else
  echo "ERROR: Cannot resolve commit SHA for $ROOT_DIR" >&2
  exit 2
fi

if [[ -f "$PACKAGE_RESOLVED_PATH" ]]; then
  PKG_RESOLVED_ARGS=(--package-resolved "$PACKAGE_RESOLVED_PATH")
else
  PKG_RESOLVED_ARGS=(--package-resolved "$PACKAGE_RESOLVED_PATH")
fi
if [[ -n "${CILICILI_PACKAGE_RESOLVED_SHA:-}" ]]; then
  PKG_RESOLVED_ARGS+=(--package-resolved-sha "$CILICILI_PACKAGE_RESOLVED_SHA")
fi
if [[ -n "${CILICILI_PACKAGE_RESOLVED_SOURCE:-}" ]]; then
  PKG_RESOLVED_ARGS+=(--package-resolved-source "$CILICILI_PACKAGE_RESOLVED_SOURCE")
fi
STAGING_ROOT="${CILICILI_STAGING_ROOT:-$(python3 "$TOOL_ROOT_DIR/Scripts/build-cache.py" staging-root)}"
LOG_DIR="$STAGING_ROOT/logs"
LOG_PATH="$LOG_DIR/release-unsigned-ipa.log"
METRICS_PATH="$LOG_DIR/release-build-metrics.json"
STAGE_PAYLOAD_DIR="$STAGING_ROOT/release-payload"

if [[ "$DRY_RUN" == "1" ]]; then
  DD_PATH="${CILICILI_DERIVED_DATA_PATH:-$(python3 "$TOOL_ROOT_DIR/Scripts/build-cache.py" path)}"
  LIBMPV_SHA="stock"
  DRY_NATIVE_ARGS=()
  if [[ -f "$PATCHED_LIBMPV" ]]; then
    LIBMPV_SHA="$(shasum -a 256 "$PATCHED_LIBMPV" | awk '{print $1}')"
    if [[ "$LIBMPV_SHA" != "$EXPECTED_LIBMPV_SHA" ]]; then
      echo "ERROR: Patched Libmpv SHA-256 mismatch: $LIBMPV_SHA (expected $EXPECTED_LIBMPV_SHA)" >&2
      exit 1
    fi
    DRY_NATIVE_ARGS+=(--native-resize)
  fi
  CACHE_JSON="$(python3 "$TOOL_ROOT_DIR/Scripts/build-cache.py" check-key \
    --derived-data "$DD_PATH" \
    --configuration Release \
    --sdk iphoneos \
    --arch arm64 \
    --swift-mode wholemodule \
    --libmpv-sha "$LIBMPV_SHA" \
    "${DRY_NATIVE_ARGS[@]}" \
    --worktree "$ROOT_DIR" \
    "${PKG_RESOLVED_ARGS[@]}")"
  echo "[DRY-RUN] projectRoot=$ROOT_DIR toolRoot=$TOOL_ROOT_DIR commit=$COMMIT_SHA"
  echo "[DRY-RUN] derivedData=$DD_PATH"
  echo "[DRY-RUN] sourcePackages=$SOURCE_PACKAGES_DIR"
  echo "[DRY-RUN] stagingRoot=$STAGING_ROOT"
  echo "[DRY-RUN] packageResolved=$PACKAGE_RESOLVED_PATH"
  echo "[DRY-RUN] libmpvSha=$LIBMPV_SHA"
  echo "[DRY-RUN] cacheKey=$CACHE_JSON"
  echo "[DRY-RUN] globalLock=$(python3 "$TOOL_ROOT_DIR/Scripts/build-cache.py" global-lock-path)"
  python3 "$TOOL_ROOT_DIR/Scripts/build-cache.py" status
  exit 0
fi

# Window guard for local heavy rebuilds (CI runners and explicit approvals bypass).
if [[ "${GITHUB_ACTIONS:-}" != "true" && "${BUILD_WINDOW_APPROVED:-}" != "1" ]]; then
  echo "ERROR: Heavy Release IPA build requires explicit user window (set BUILD_WINDOW_APPROVED=1) or --dry-run." >&2
  exit 2
fi
if [[ "${GITHUB_ACTIONS:-}" != "true" && "${ALLOW_NIGHT_BUILD:-}" != "1" ]]; then
  LOCAL_HHMM="$(TZ=Asia/Shanghai date +%H%M)"
  if (( 10#$LOCAL_HHMM >= 2300 || 10#$LOCAL_HHMM < 830 )); then
    echo "ERROR: Refusing heavy Release build during quiet window (${LOCAL_HHMM} CST; blocked 23:00-08:30). Set ALLOW_NIGHT_BUILD=1 only with explicit approval." >&2
    exit 2
  fi
fi

if [[ "${CILICILI_CACHE_LOCK_HELD:-}" != "${CILICILI_DERIVED_DATA_PATH:-}" || -z "${CILICILI_DERIVED_DATA_PATH:-}" ]]; then
  exec python3 "$TOOL_ROOT_DIR/Scripts/build-cache.py" run -- zsh "$0" "$@"
fi
DERIVED_DATA_PATH="$CILICILI_DERIVED_DATA_PATH"
EXPORT_DIR="${CILICILI_EXPORT_DIR:-$ROOT_DIR/build/release-unsigned-ipa}"
IPA_PATH="$EXPORT_DIR/bili-release-unsigned.ipa"

mkdir -p "$EXPORT_DIR" "$LOG_DIR" "$SOURCE_PACKAGES_DIR" "$STAGING_ROOT"

T_START="$(python3 -c 'import time; print(time.monotonic())')"
T_SPM=0
T_XCODE=0
T_PACK=0
ACTUAL_LIBMPV_SHA="stock"
NATIVE_RESIZE_ARGS=()

EXTRA_XCODEBUILD_ARGS=()
if [[ -f "$PATCHED_LIBMPV" ]]; then
  ACTUAL_LIBMPV_SHA="$(shasum -a 256 "$PATCHED_LIBMPV" | awk '{print $1}')"
  if [[ "$ACTUAL_LIBMPV_SHA" != "$EXPECTED_LIBMPV_SHA" ]]; then
    echo "ERROR: Patched Libmpv SHA-256 mismatch: $ACTUAL_LIBMPV_SHA (expected $EXPECTED_LIBMPV_SHA)" >&2
    exit 1
  fi
  SP_LIBMPV="$SOURCE_PACKAGES_DIR/artifacts/mpvkit/Libmpv/Libmpv.xcframework/ios-arm64/Libmpv.framework/Libmpv"
  if [[ ! -f "$SP_LIBMPV" ]]; then
    echo "Resolving Swift packages into isolated Release cache ($SOURCE_PACKAGES_DIR) ..."
    TS0="$(python3 -c 'import time; print(time.monotonic())')"
    xcodebuild -resolvePackageDependencies \
      -project "$ROOT_DIR/bili.xcodeproj" \
      -scheme bili \
      -derivedDataPath "$DERIVED_DATA_PATH" \
      -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_DIR" > "$LOG_PATH" 2>&1
    T_SPM="$(python3 -c "import time; print(round(time.monotonic() - $TS0, 3))")"
  fi
  if [[ -f "$SP_LIBMPV" ]]; then
    cp -f "$PATCHED_LIBMPV" "$SP_LIBMPV"
    EXTRA_XCODEBUILD_ARGS+=(SWIFT_ACTIVE_COMPILATION_CONDITIONS="\$(inherited) CILICILI_MOLTENVK_NATIVE_RESIZE")
    NATIVE_RESIZE_ARGS+=(--native-resize)
    echo "Injected verified patched Libmpv (${ACTUAL_LIBMPV_SHA:0:12}) into isolated Release SPM cache"
  fi
fi

CACHE_STATUS_JSON="$(python3 "$TOOL_ROOT_DIR/Scripts/build-cache.py" check-key \
  --derived-data "$DERIVED_DATA_PATH" \
  --configuration Release \
  --sdk iphoneos \
  --arch arm64 \
  --swift-mode wholemodule \
  --libmpv-sha "$ACTUAL_LIBMPV_SHA" \
  "${NATIVE_RESIZE_ARGS[@]}" \
  --worktree "$ROOT_DIR" \
  "${PKG_RESOLVED_ARGS[@]}")"

echo "Building Release (unsigned, device, bundle ID: $BUNDLE_IDENTIFIER) ..."
TX0="$(python3 -c 'import time; print(time.monotonic())')"
if ! xcodebuild build \
    -project "$ROOT_DIR/bili.xcodeproj" \
    -scheme bili \
    -configuration Release \
    -sdk iphoneos \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    -clonedSourcePackagesDirPath "$SOURCE_PACKAGES_DIR" \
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
T_XCODE="$(python3 -c "import time; print(round(time.monotonic() - $TX0, 3))")"

APP_PATH="$DERIVED_DATA_PATH/Build/Products/Release-iphoneos/bili.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "Build succeeded but app bundle not found: $APP_PATH" >&2
  exit 1
fi

echo "Packaging IPA (stripping empty/stub frameworks in /private/tmp staging copy, NOT DerivedData) ..."
TP0="$(python3 -c 'import time; print(time.monotonic())')"
PAYLOAD_DIR="$STAGE_PAYLOAD_DIR/Payload"
rm -rf "$STAGE_PAYLOAD_DIR" "$IPA_PATH"
mkdir -p "$PAYLOAD_DIR"
ditto "$APP_PATH" "$PAYLOAD_DIR/bili.app"
zsh "$TOOL_ROOT_DIR/Scripts/remove-empty-frameworks.sh" "$PAYLOAD_DIR/bili.app"

(cd "$STAGE_PAYLOAD_DIR" && zip -qry "$IPA_PATH" Payload)
STAGE_INFO_PLIST="$PAYLOAD_DIR/bili.app/Info.plist"
cp -f "$STAGE_INFO_PLIST" "$STAGING_ROOT/.staged-Info.plist"
rm -rf "$STAGE_PAYLOAD_DIR"
T_PACK="$(python3 -c "import time; print(round(time.monotonic() - $TP0, 3))")"

python3 "$TOOL_ROOT_DIR/Scripts/build-cache.py" write-key \
  --derived-data "$DERIVED_DATA_PATH" \
  --configuration Release \
  --sdk iphoneos \
  --arch arm64 \
  --swift-mode wholemodule \
  --libmpv-sha "$ACTUAL_LIBMPV_SHA" \
  "${NATIVE_RESIZE_ARGS[@]}" \
  --worktree "$ROOT_DIR" \
  "${PKG_RESOLVED_ARGS[@]}" > /dev/null

T_TOTAL="$(python3 -c "import time; print(round(time.monotonic() - $T_START, 3))")"

python3 - "$STAGING_ROOT/.staged-Info.plist" "$IPA_PATH" "$COMMIT_SHA" "$METRICS_PATH" "$T_SPM" "$T_XCODE" "$T_PACK" "$T_TOTAL" "$CACHE_STATUS_JSON" "$ACTUAL_LIBMPV_SHA" "$DERIVED_DATA_PATH" "$SOURCE_PACKAGES_DIR" <<'PY'
import hashlib
import json
import os
import plistlib
import shutil
import sys
from pathlib import Path

(
    info_path, ipa_path, commit_sha, metrics_path,
    t_spm, t_xcode, t_pack, t_total, cache_json, libmpv_sha, dd_path, sp_path
) = sys.argv[1:]

info_p = Path(info_path)
ipa_p = Path(ipa_path)
with info_p.open("rb") as handle:
    info = plistlib.load(handle)
version = str(info["CFBundleShortVersionString"])
build = str(info["CFBundleVersion"])
bundle_id = str(info["CFBundleIdentifier"])
digest = hashlib.sha256(ipa_p.read_bytes()).hexdigest()
metadata = {
    "bundle_id": bundle_id,
    "version": version,
    "build": build,
    "sha256": digest,
    "commit": commit_sha,
    "signed": False,
}
ipa_p.with_suffix(".ipa.sha256").write_text(f"{digest}  {ipa_p.name}\n")
(ipa_p.parent / "build-info.json").write_text(json.dumps(metadata, indent=2) + "\n")
info_p.unlink(missing_ok=True)

usage = shutil.disk_usage(ipa_p.parent)
metrics = {
    **metadata,
    "derived_data_path": dd_path,
    "source_packages_path": sp_path,
    "libmpv_sha256": libmpv_sha,
    "cache": json.loads(cache_json),
    "stages_sec": {
        "spm_resolve": float(t_spm),
        "xcodebuild": float(t_xcode),
        "package_ipa": float(t_pack),
        "total": float(t_total),
    },
    "free_gb_after": round(usage.free / (1024 ** 3), 2),
}
Path(metrics_path).write_text(json.dumps(metrics, indent=2) + "\n")
if output_path := os.environ.get("GITHUB_OUTPUT"):
    with open(output_path, "a") as handle:
        handle.write(f"bundle_id={bundle_id}\nversion={version}\nbuild={build}\n")
print(f"Packaged {bundle_id} version {version} build {build}; SHA-256 {digest}")
print(f"Metrics: {metrics_path} (total={t_total}s xcode={t_xcode}s spm={t_spm}s pack={t_pack}s free={metrics['free_gb_after']} GiB)")
PY

echo "Unsigned Release IPA: $IPA_PATH"
echo "Build log: $LOG_PATH"