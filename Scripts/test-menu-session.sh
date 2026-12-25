#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/modules.sh

work="$(mktemp -d "${TMPDIR:-/tmp}/wayline-menu.XXXXXX")"
trap 'rm -rf "$work"' EXIT
build_modules "$(uname -m)" "$work"

# Compile the application with a test entry point. Same-file extensions let the
# test exercise the private menu and window model without production test hooks.
cp -R Wayline "$work/Wayline"
sources=()
while IFS= read -r file; do
    case "$file" in
        Wayline/App/LocalProxy.swift)
            cp "$file" "$work/LocalProxy.swift"
            cat >> "$work/LocalProxy.swift" <<'SWIFT'

extension LocalProxy {
    func setTestRate(_ tick: Int, _ down: Double, _ up: Double) { rates[tick] = (down, up) }
    func setTestApplying(_ value: Bool) { applying = value }
    func testTUNStartupErrors() async {
        precondition(capture == nil && tunBridge == nil && tunID == nil)
        let id = UUID(), pipe = DNSIssue("pipe")
        tunID = id
        tunNetwork = nil // invalidated by the DNS notification before rollback
        let revoked = await rollbackTUNStartup(id, error: pipe)
        precondition(revoked as? TUNStartupFailure == .network && tunID == nil)
        tunID = id
        tunNetwork = DNSNetwork()
        let timeout = await rollbackTUNStartup(id, error: pipe)
        precondition((timeout as? DNSIssue)?.message == pipe.message)
        tunID = id
        let cancelled = await rollbackTUNStartup(id, error: CancellationError())
        precondition(cancelled is CancellationError)
    }
    func testTUNControllerDuringReload() async throws {
        precondition(!applying)
        defer { applying = false }
        try await checkTUNController {
            applying = true
            throw RuntimeFailure.unavailable
        }
        try await checkTUNController { fatalError("blocked on an active reload") }
        for failure in [RuntimeFailure.mismatch, .unavailable] {
            applying = false
            do {
                try await checkTUNController {
                    applying = failure == .mismatch
                    throw failure
                }
                fatalError("ignored a lost session or an idle controller failure")
            } catch let issue as RuntimeFailure where issue == failure {}
        }
    }
}
SWIFT
            ;;
        Wayline/App/AppInstallation.swift)
            cp "$file" "$work/AppInstallation.swift"
            cat >> "$work/AppInstallation.swift" <<'SWIFT'

extension AppInstallation {
    func testPreparation(_ session: AppSession, hadService: Bool) async throws {
        guard preview else { throw CancellationError() }
        let previous = await stop(session)
        try finishUpdate(session, previous: previous, hadService: hadService, reusableService: nil, candidate: nil)
    }
}
SWIFT
            ;;
        Wayline/App/OnlineUpdate.swift)
            # Exercise the actual swap and setup migration without launching an application.
            sed 's/try launcher.run()/try UpdateLaunchFixture.check(launcher, app: destination, service: service)/' "$file" > "$work/OnlineUpdate.swift"
            grep -q 'try UpdateLaunchFixture.check' "$work/OnlineUpdate.swift" ;;
        Wayline/App/WaylineApp.swift)
            sed '/^@main$/d' "$file" > "$work/WaylineApp.swift" ;;
        Wayline/Features/MenuBar/WaylineMenu.swift)
            cat "$file" Tests/MenuSessionTests.swift Tests/SoftwareUpdateTests.swift Tests/ServerSessionTests.swift Tests/LocalAppTests.swift Tests/SystemCaptureTests.swift Tests/ConfigurationBurstTests.swift > "$work/WaylineMenu.swift" ;;
        Wayline/Features/Overview/OverviewModel.swift)
            sed '/let output = try await Task.detached/i\
            Self.testCompositionCount += 1
' "$file" > "$work/OverviewModel.swift"
            printf '\nextension OverviewModel { static var testCompositionCount = 0 }\n' >> "$work/OverviewModel.swift" ;;
        Wayline/Features/DNS/DNSModel.swift)
            cp "$file" "$work/DNSModel.swift"
            printf '\nextension DNSModel { func setTestProtectionError(_ message: String?) { protectionError = message } }\n' >> "$work/DNSModel.swift" ;;
        Wayline/Features/DNS/DNSDiagnostics.swift)
            sed 's/^    var body: some View {$/    var example: DNSRecord? = nil\
    @ViewBuilder var body: some View {\
        if let example { details(example) } else { dialogBody }\
    }\
    private var dialogBody: some View {/' "$file" > "$work/DNSDiagnostics.swift" ;;
        Wayline/Navigation/MainWindow.swift)
            cp "$file" "$work/MainWindow.swift"
            printf '\nextension MainWindow { var testedModel: OverviewModel { model } }\n' >> "$work/MainWindow.swift" ;;
        *) sources+=("$work/$file") ;;
    esac
done < <(find Wayline -name '*.swift' | sort)

xcrun swiftc -j 4 "${flags[@]}" -D DEBUG -D COMMAND_LINE_BUILD -module-name Wayline \
    "${sources[@]}" "$work"/*.swift "${objects[@]}" -o "$work/MenuSessionTests"
cp "$work"/Wayline/Resources/Flags/Flag-*.png "$work/"
cp "$work"/Wayline/Resources/Service-*.svg "$work/"
cp "$work/Wayline/Resources/Icons/Personal/"*.svg "$work/"
if [[ "${1:-}" == --software-update || "${1:-}" == --server-checks || -n "${WAYLINE_CAPTURE_PREVIEW:-}" ]]; then
    app="$work/UpdateTest.app/Contents"
    mkdir -p "$app/MacOS" "$app/Resources"
    cp "$work/MenuSessionTests" "$app/MacOS/Wayline"
    cp Configuration/CommandLineInfo.plist "$app/Info.plist"
    plutil -replace CFBundleIdentifier -string local.wayline.update-test "$app/Info.plist"
    for catalog in Wayline/Resources/*.xcstrings; do
        python3 -I Scripts/compile-string-catalog.py "$catalog" "$app/Resources"
    done
    for language in en zh-Hans; do
        if [[ -n "${WAYLINE_CAPTURE_PREVIEW:-}" ]]; then
            mkdir -p "$WAYLINE_CAPTURE_PREVIEW/$language"
            WAYLINE_CAPTURE_PREVIEW="$WAYLINE_CAPTURE_PREVIEW/$language" "$app/MacOS/Wayline" --capture-controls -AppleLanguages "($language)"
        fi
        if [[ "${1:-}" == --server-checks && -n "${WAYLINE_SERVER_PREVIEW:-}" ]]; then
            mkdir -p "$WAYLINE_SERVER_PREVIEW/$language"
            WAYLINE_SERVER_PREVIEW="$WAYLINE_SERVER_PREVIEW/$language" "$app/MacOS/Wayline" "$1" -AppleLanguages "($language)"
        elif [[ "${1:-}" == --software-update || "${1:-}" == --server-checks ]]; then
            "$app/MacOS/Wayline" "$1" -AppleLanguages "($language)"
        fi
    done
    if [[ "${1:-}" == --software-update || "${1:-}" == --server-checks ]]; then exit; fi
fi
if [[ "${1:-}" == --tun-startup-errors ]]; then
    /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$work/MenuSessionTests" "$1"
    exit
fi
if [[ "${1:-}" == --benchmark-proxies || "${1:-}" == --dock-reopen ]]; then
    "$work/MenuSessionTests" "$1"
    exit
fi
"$work/MenuSessionTests"

if [[ "${1:-}" == --local-runtime ]]; then
    test -f .build/Wayline.app/Contents/Helpers/WaylineCore
    app="$work/RuntimeTest.app"
    cp -R .build/Wayline.app "$app"
    cp "$work/MenuSessionTests" "$app/Contents/MacOS/Wayline"
    plutil -replace CFBundleIdentifier -string local.wayline.runtime-test "$app/Contents/Info.plist"
    leaf="$(python3 -I Scripts/signing.py)"
    codesign --force --timestamp=none --sign "$leaf" "$app"
    python3 -I Tests/LocalApp.py "$app/Contents/MacOS/Wayline"
fi
