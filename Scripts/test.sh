#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
developer="$(xcode-select -p)"
if [[ "$developer" == */CommandLineTools ]]; then
    # Standalone SwiftPM needs the framework directory at compile and run time.
    frameworks="$developer/Library/Developer/Frameworks"
    # Swift Build in standalone Swift 6.4 can fail during plist initialization.
    # Keep this workaround scoped to that toolchain, as native is deprecated.
    test_args=(--package-path Packages/WaylineKit --disable-xctest)
    if [[ "$(swift --version 2>&1)" == *"Swift version 6.4."* ]]; then
        test_args+=(--build-system native)
    fi
    # Some CLT installations ship the Testing overlay binary without its Swift module.
    if [[ -d "$frameworks/Testing.framework/Modules/Testing.swiftcrossimport" &&
          ! -d "$frameworks/_Testing_Foundation.framework/Modules" ]]; then
        test_args+=(-Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays)
    fi
    swift test "${test_args[@]}" \
        -Xswiftc "-F$frameworks" -Xlinker -rpath -Xlinker "$frameworks" "$@"
else
    swift test --package-path Packages/WaylineKit "$@"
fi
