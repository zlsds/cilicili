#!/bin/zsh
set -euo pipefail

APP_PATH="${1:-}"

if [[ -z "$APP_PATH" || ! -d "$APP_PATH" ]]; then
  echo "Usage: ${0:t} /path/to/App.app" >&2
  exit 1
fi

main_exec_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_PATH/Info.plist" 2>/dev/null || true)"
main_exec_path=""
linked_rpaths=""
if [[ -n "$main_exec_name" && -f "$APP_PATH/$main_exec_name" ]]; then
  main_exec_path="$APP_PATH/$main_exec_name"
  linked_rpaths="$(otool -L "$main_exec_path" 2>/dev/null || true)"
fi

empty_frameworks=()
while IFS= read -r -d '' framework; do
  top_level_payload="$(find "$framework" -maxdepth 1 \( -type f -o -type l \) -print -quit)"
  if [[ -z "$top_level_payload" ]]; then
    empty_frameworks+=("$framework")
    continue
  fi
  # Xcode emits 32 KB dummy stub frameworks with MinimumOSVersion=100.0 for statically linked
  # XCFrameworks (e.g. MPVKit). Strip them when unreferenced by the main executable so iOS
  # installd never rejects MinimumOSVersion=100.0.
  if [[ -n "$main_exec_path" && -f "$framework/Info.plist" ]]; then
    min_os="$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$framework/Info.plist" 2>/dev/null || true)"
    fw_base="$(basename "$framework")"
    fw_name="${fw_base%.framework}"
    if [[ "$min_os" == "100.0" ]] && ! printf '%s\n' "$linked_rpaths" | grep -Fq "@rpath/${fw_base}/${fw_name}"; then
      empty_frameworks+=("$framework")
    fi
  fi
done < <(find "$APP_PATH" -type d -name '*.framework' -print0)

for framework in "${empty_frameworks[@]}"; do
  echo "Removing empty/stub framework: ${framework#$APP_PATH/}"
  rm -rf "$framework"
done

if [[ -d "$APP_PATH/Frameworks" && -z "$(find "$APP_PATH/Frameworks" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
  rmdir "$APP_PATH/Frameworks"
fi

echo "Removed ${#empty_frameworks[@]} empty/stub framework(s) from ${APP_PATH:t}."
