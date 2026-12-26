#!/bin/bash
# Explicit native app build only; no install, launch, device or publication.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="${1:?supply dedicated /private/tmp build directory}"
[[ "$scratch" = /private/tmp/* ]] || { echo "HOLD: use a dedicated /private/tmp directory"; exit 1; }
mkdir -p "$scratch"
export CILI_MAC_ENABLE_MPV=1
swift package --package-path MacClient --scratch-path "$scratch/swiftpm" resolve
swift package --package-path MacClient --scratch-path "$scratch/swiftpm" describe --type json > "$scratch/describe.json"
swift package --package-path MacClient --scratch-path "$scratch/swiftpm" dump-package > "$scratch/dump.json"
python3 Scripts/test-provenance.py snapshot --output "$scratch/prebuild.json"
swift build --package-path MacClient --scratch-path "$scratch/swiftpm" -c debug --product CiliciliMac 2>&1 | tee "$scratch/build.log"
bindir="$(swift build --package-path MacClient --scratch-path "$scratch/swiftpm" -c debug --show-bin-path)"
app="$scratch/Cilicili.app"
mkdir -p "$app/Contents/MacOS"
cp "$bindir/CiliciliMac" "$app/Contents/MacOS/CiliciliMac"
cp MacClient/Info.plist "$app/Contents/Info.plist"
printf '{"test_ids":["native-app-compile-only"],"conditions":{"mpv":true}}\n' > "$scratch/scope.json"
python3 Scripts/test-provenance.py receipt --snapshot "$scratch/prebuild.json" \
  --app "$app" --platform macos --configuration Debug --runtime "$(sw_vers -productVersion)" \
  --kind build-only --result not-measured --scope "$scratch/scope.json" \
  --mac-describe "$scratch/describe.json" --mac-dump "$scratch/dump.json" \
  --dependency-lock MacClient/Package.resolved --build-evidence "$scratch/build.log" --output "$scratch/receipt.json"
