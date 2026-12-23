# Use SwiftPM for the same dependency graph (including Yams) as Xcode.
build_modules() {
    local arch="$1" bin
    dir="$2"
    mkdir -p "$dir"
    # Also target 15 in dependencies to avoid linking legacy Swift compatibility libraries.
    local args=(--package-path Packages/WaylineKit -c "${WAYLINE_CONFIGURATION:-debug}" --triple "$arch-apple-macosx15.0"
                -Xswiftc -target -Xswiftc "$arch-apple-macosx15.0")
    if [[ "$(xcode-select -p)" == */CommandLineTools && "$(swift --version 2>&1)" == *"Swift version 6.4."* ]]; then
        args+=(--build-system native)
    fi
    xcrun swift build "${args[@]}" --product WaylineStandalone
    bin="$(xcrun swift build "${args[@]}" --show-bin-path)"
    flags=(-swift-version 6 -parse-as-library -target "$arch-apple-macos15.0" -module-cache-path .build/cache
           -I "$dir/Modules" -I Packages/WaylineKit/Sources/CWaylineHTTP/include -I Packages/WaylineKit/.build/checkouts/Yams/Sources/CYaml/include)
    # SwiftPM can replace its archive while swiftc is compiling the app (for
    # example when tests run in another session). Link the completed snapshot.
    cp -R "$bin/Modules" "$dir/Modules"
    cp "$bin/libWaylineStandalone.a" "$dir/libWaylineStandalone.a"
    objects=("$dir/libWaylineStandalone.a" -lcurl)
}
