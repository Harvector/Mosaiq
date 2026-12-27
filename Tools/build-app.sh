#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ "$(uname -m)" != arm64 ]]; then
    printf '%s\n' 'Apple Silicon のネイティブ環境でビルドしてください。' >&2
    exit 1
fi

case "${1:-release}" in
    release) settings=(-O -whole-module-optimization) ;;
    debug) settings=(-Onone -g) ;;
    *) printf '%s\n' '使い方: Tools/build-app.sh [release|debug]' >&2; exit 1 ;;
esac

sdk="$(xcrun --sdk macosx --show-sdk-path)"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$PWD/.build/app-bin"
xcrun swiftc -sdk "$sdk" -target arm64-apple-macosx14.0 -swift-version 5 \
    -parse-as-library -module-name Signage "${settings[@]}" \
    -module-cache-path "$CLANG_MODULE_CACHE_PATH" Sources/Signage/*.swift \
    -o "$PWD/.build/app-bin/Signage"

app="$PWD/dist/Mosaïq.app"
# Start from an empty bundle. Overwriting in place would invalidate the signature of a copy that is still running.
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Tools/Signage.icns "$app/Contents/Resources/Signage.icns"
cp Tools/Info.plist "$app/Contents/Info.plist"
cp "$PWD/.build/app-bin/Signage" "$app/Contents/MacOS/Mosaiq"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
