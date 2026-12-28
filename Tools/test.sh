#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/clang-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$CLANG_MODULE_CACHE_PATH"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
developer="$(xcode-select -p)"
frameworks="$developer/Library/Developer/Frameworks"
flags=()
if [[ -d "$frameworks/Testing.framework" ]]; then
    flags=(-Xlinker -rpath -Xlinker "$frameworks" -Xlinker -rpath -Xlinker "$developer/Library/Developer/usr/lib")
    testing_macros="$developer/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
    if [[ -f "$testing_macros" ]]; then
        flags+=(-Xswiftc -Xfrontend -Xswiftc -load-plugin-library -Xswiftc -Xfrontend -Xswiftc "$testing_macros")
    fi
fi
# bash 3.2 (the macOS default) treats expanding an empty array under `set -u` as an
# unbound-variable error, so only expand `flags` when it has elements.
swift test --disable-sandbox --manifest-cache none --disable-xctest ${flags[@]+"${flags[@]}"} "$@"
