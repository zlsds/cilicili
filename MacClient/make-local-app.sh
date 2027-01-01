#!/bin/sh
# Builds only an unsigned-development local bundle. Never opens, installs or publishes it.
set -eu
cd "$(dirname "$0")"
cache="${CILI_MAC_CACHE:-/private/tmp/cili-mac-native-cache}"
nice -n 15 swift build --scratch-path "$cache" -j "${CILI_MAC_JOBS:-$(sysctl -n hw.ncpu)}"
bindir="$(swift build --scratch-path "$cache" --show-bin-path)"
app="$cache/local/Cilicili.app"
mkdir -p "$app/Contents/MacOS"
cp "$bindir/CiliciliMac" "$app/Contents/MacOS/CiliciliMac"
cp Info.plist "$app/Contents/Info.plist"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
printf '%s\n' "$app"
