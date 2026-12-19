#!/bin/zsh
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <mpv-v0.42.0-source> <mpvkit-artifacts-dir> <output-libmpv>" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SOURCE_DIR="$(cd "$1" && pwd)"
ARTIFACTS_DIR="$(cd "$2" && pwd)"
OUTPUT_PATH="$3"

if [[ "$(cat "$SOURCE_DIR/MPV_VERSION" 2>/dev/null)" != "0.42.0" ]]; then
  echo "Expected mpv v0.42.0 source at $SOURCE_DIR" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cili-libmpv.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
cp -R "$SOURCE_DIR" "$WORK_DIR/work"

for patch in \
  MPVKit-moltenvk-context.patch \
  mpv-v0.42.0-moltenvk-native-resize.patch \
  mpv-v0.42.0-moltenvk-vulkan-header.patch \
  mpv-v0.42.0-playback-rate-r4.patch \
  mpv-r4-to-fusion.patch \
  mpv-r4-to-fusion-tests.patch
do
  (cd "$WORK_DIR/work" && git apply "$SCRIPT_DIR/$patch")
done
if ! cmp -s \
  "$SCRIPT_DIR/context_moltenvk.m" \
  "$WORK_DIR/work/video/out/vulkan/context_moltenvk.m"
then
  echo "Patched context_moltenvk.m does not match the checked-in source copy" >&2
  exit 1
fi

BASE_LIBMPV="$ARTIFACTS_DIR/Libmpv/Libmpv.xcframework/ios-arm64/Libmpv.framework/Libmpv"
if [[ ! -f "$BASE_LIBMPV" ]]; then
  echo "MPVKit Libmpv artifact not found: $BASE_LIBMPV" >&2
  exit 1
fi

EXPECTED_BASE_SHA="${CILICILI_BASE_LIBMPV_SHA256:-8cf587d8fe2cf183a7613cf565e5a50429f3c504989b1fe9dbefa7e59bc08dea}"
ACTUAL_BASE_SHA="$(shasum -a 256 "$BASE_LIBMPV" | awk '{print $1}')"
if [[ "$ACTUAL_BASE_SHA" != "$EXPECTED_BASE_SHA" ]]; then
  echo "MPVKit Libmpv is not pristine 1.1.1 stock: $ACTUAL_BASE_SHA (expected $EXPECTED_BASE_SHA)" >&2
  exit 1
fi

CLANG="${CILICILI_CLANG:-/Library/Developer/CommandLineTools/usr/bin/clang}"
IPHONEOS_SDK="${CILICILI_IPHONEOS_SDK:-/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk}"
if [[ ! -x "$CLANG" || ! -d "$IPHONEOS_SDK" ]]; then
  echo "Required iOS compiler or SDK is missing: $CLANG / $IPHONEOS_SDK" >&2
  exit 1
fi
VULKAN_HEADERS_DIR="${CILICILI_VULKAN_HEADERS_DIR:-}"
if [[ -z "$VULKAN_HEADERS_DIR" || ! -f "$VULKAN_HEADERS_DIR/include/vulkan/vulkan.h" ]]; then
  echo "Set CILICILI_VULKAN_HEADERS_DIR to Vulkan-Headers v1.4.328" >&2
  exit 1
fi

mkdir -p "$WORK_DIR/include" "$WORK_DIR/objects"
for framework in Libavutil Libavcodec Libavformat Libavfilter Libswscale Libswresample Libplacebo; do
  header_dir="$ARTIFACTS_DIR/$framework/$framework.xcframework/ios-arm64/$framework.framework/Headers"
  if [[ ! -d "$header_dir" ]]; then
    echo "MPVKit headers not found: $header_dir" >&2
    exit 1
  fi
  ln -s "$header_dir" "$WORK_DIR/include/${framework:l}"
done
cat > "$WORK_DIR/include/config.h" <<'EOF'
#define HAVE_POSIX 1
#define HAVE_LIBPLACEBO 1
#define HAVE_VULKAN 1
#define HAVE_VIDEOTOOLBOX_PL 1
#define HAVE_MAC_THREAD_NAME 1
EOF
mkdir -p "$WORK_DIR/context"
cat > "$WORK_DIR/context/config.h" <<'EOF'
#define HAVE_POSIX 1
#define HAVE_COCOA 0
#define HAVE_VULKAN 1
#define HAVE_VIDEOTOOLBOX_PL 1
#define HAVE_LIBPLACEBO 1
EOF
cp "$SCRIPT_DIR/context_moltenvk.m" "$WORK_DIR/context_moltenvk.m"
(cd "$WORK_DIR" && "$CLANG" -O2 -target arm64-apple-ios26.1 -isysroot "$IPHONEOS_SDK" \
  -Icontext -Iinclude -Iwork -Iwork/video/out/vulkan \
  -I"$VULKAN_HEADERS_DIR/include" \
  -c context_moltenvk.m -o objects/video_out_vulkan_context_moltenvk.m.o)

for spec in \
  "player/audio.c:player_audio" \
  "player/video.c:player_video" \
  "player/client.c:player_client" \
  "audio/out/buffer.c:audio_out_buffer" \
  "audio/out/cili_exchange_host.c:cili_exchange_host" \
  "audio/out/cili_tempo_exchange.c:cili_tempo_exchange"
do
  source="${spec%%:*}"
  object="${spec##*:}"
  (
    cd "$WORK_DIR"
    "$CLANG" -std=c11 -D_DARWIN_C_SOURCE -O2 \
      -target arm64-apple-ios15.0 -isysroot "$IPHONEOS_SDK" \
      -Iinclude -Iwork -Iwork/include \
      -c "work/$source" -o "objects/$object.c.o"
  )
done

export ZERO_AR_DATE=1
/usr/bin/lipo -thin arm64 "$BASE_LIBMPV" -output "$WORK_DIR/reference.a"
moltenvk_sha="$(/usr/bin/ar -p "$WORK_DIR/reference.a" video_out_vulkan_context_moltenvk.m.o | shasum -a 256 | awk '{print $1}')"
if [[ "$moltenvk_sha" != "b940e1ac14159c6a95d054b8f58649f7c2654156a17ff0b6e7c1789456c3983d" ]]; then
  echo "MPVKit MoltenVK object does not match pristine 1.1.1 stock: $moltenvk_sha" >&2
  exit 1
fi

cp "$WORK_DIR/reference.a" "$WORK_DIR/candidate.a"
/usr/bin/ar -r "$WORK_DIR/candidate.a" \
  "$WORK_DIR/objects/video_out_vulkan_context_moltenvk.m.o" \
  "$WORK_DIR/objects/player_audio.c.o" \
  "$WORK_DIR/objects/player_video.c.o" \
  "$WORK_DIR/objects/player_client.c.o" \
  "$WORK_DIR/objects/audio_out_buffer.c.o" \
  "$WORK_DIR/objects/cili_exchange_host.c.o" \
  "$WORK_DIR/objects/cili_tempo_exchange.c.o"
/usr/bin/ranlib "$WORK_DIR/candidate.a"

mkdir -p "$(dirname "$OUTPUT_PATH")"
/usr/bin/lipo -create -arch arm64 "$WORK_DIR/candidate.a" -output "$OUTPUT_PATH"
symbols="$(/usr/bin/nm -gU "$WORK_DIR/candidate.a" | awk '{print $3}')"
for symbol in _cili_speed_cmd _cili_speed_gate _cili_route_revalidate _ra_ctx_vulkan_moltenvk; do
  if ! grep -qx "$symbol" <<< "$symbols"; then
    echo "Missing patched Libmpv symbol: $symbol" >&2
    exit 1
  fi
done
echo "Built patched iPhoneOS arm64 Libmpv: $OUTPUT_PATH"
