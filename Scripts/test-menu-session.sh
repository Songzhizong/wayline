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
            # Keep reconnect tests independent of the host's physical interfaces.
            sed 's/MacDNS.hasTUNUplink()/Self.testUplink()/g' "$file" > "$work/LocalProxy.swift"
            cat >> "$work/LocalProxy.swift" <<'SWIFT'

extension LocalProxy {
    static var testConnected = false
    static func testUplink() throws -> Bool { testConnected }
    func testInterruptNetwork() async { await interruptTUN(TUNStartupFailure.network) }
    func setTestRate(_ tick: Int, _ down: Double, _ up: Double) { rates[tick] = (down, up) }
    func setTestApplying(_ value: Bool) { applying = value }
    func simulateTUN(_ state: DNSModel.Protection, network: DNSNetwork = .init()) {
        precondition(tunBridge == nil)
        tunID = state == .off ? nil : UUID()
        tunNetwork = tunID == nil ? nil : network
        tunHeartbeat = state == .managedByTUN ? Task {} : nil
        retiringTUN = state == .stoppingTUN ? Task {} : nil
    }
    func testTUNStartupErrors() async {
        precondition(capture == nil && tunBridge == nil && tunID == nil)
        let id = UUID(), pipe = DNSIssue("pipe")
        tunID = id
        tunInvalidation = .network // invalidated by the DNS notification before rollback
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
    func testTUNSampleRecovery() {
        var failures = SampleFailures()
        func recover(_ error: RuntimeFailure) -> Bool {
            failures.needsRecovery(error, usingTUN: true)
        }
        for _ in 0..<10 { precondition(!recover(.communication)) }
        precondition(!recover(.mismatch) && !recover(.mismatch))
        precondition(!recover(.controllerUnavailable) && !recover(.controllerUnavailable))
        precondition(!recover(.communication))
        precondition(!recover(.controllerUnavailable) && !recover(.controllerUnavailable))
        precondition(recover(.controllerUnavailable))
        precondition(!recover(.mismatch) && !recover(.mismatch) && recover(.mismatch))
        precondition(recover(.unavailable))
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
        Wayline/App/UpdateLaunch.swift)
            # Record which bundle is live when each sync is requested. No real service.
            sed '/^        func run(in app: URL) throws {$/,/^        }$/c\
        func run(in app: URL) throws { try UpdateLaunchFixture.sync(app, installation) }
' "$file" > "$work/UpdateLaunch.swift"
            grep -q 'try UpdateLaunchFixture.sync' "$work/UpdateLaunch.swift" ;;
        Wayline/App/OnlineUpdate.swift)
            # Exercise the actual swap and setup migration without launching an application.
            sed 's/try launcher.run()/try UpdateLaunchFixture.check(launcher, app: destination, service: service)/' "$file" > "$work/OnlineUpdate.swift"
            grep -q 'try UpdateLaunchFixture.check' "$work/OnlineUpdate.swift" ;;
        Wayline/App/WaylineApp.swift)
            sed '/^@main$/d' "$file" > "$work/WaylineApp.swift" ;;
        Wayline/Features/MenuBar/WaylineMenu.swift)
            cat "$file" Tests/MenuSessionTests.swift Tests/AnalysisNavigationTests.swift Tests/DNSHandoffTests.swift Tests/SoftwareUpdateTests.swift Tests/ServerSessionTests.swift Tests/ServiceSelectionSessionTests.swift Tests/LocalAppTests.swift Tests/SystemCaptureTests.swift Tests/ConfigurationBurstTests.swift > "$work/WaylineMenu.swift" ;;
        Wayline/Features/Overview/ServiceChecks.swift)
            cp "$file" "$work/ServiceChecks.swift"
            cat >> "$work/ServiceChecks.swift" <<'SWIFT'

extension ServiceChecks {
    func previewRestrictedService(_ target: ServiceTarget) {
        results[target.id] = ServiceResult(.reachable, milliseconds: 280, code: 403)
    }
}
SWIFT
            ;;
        Wayline/Features/Overview/OverviewModel.swift)
            sed '/let rules = ruleCache/i\
            Self.testCompositionCount += 1
' "$file" > "$work/OverviewModel.swift"
            printf '\nextension OverviewModel { static var testCompositionCount = 0 }\n' >> "$work/OverviewModel.swift" ;;
        Wayline/Features/DNS/DNSEditor.swift)
            cp "$file" "$work/DNSEditor.swift"
            cat >> "$work/DNSEditor.swift" <<'SWIFT'

extension DNSEditor {
    init(model: DNSModel, testBootstrap: String) {
        self.init(model: model, panel: .policy)
        var next = model.settings
        next.bootstrap = testBootstrap
        _draft = .init(initialValue: next)
    }
}
SWIFT
            ;;
        Wayline/Features/DNS/DNSModel.swift)
            sed 's/try MacDNS.current()/try Self.fixtureNetwork ?? MacDNS.current()/g' "$file" > "$work/DNSModel.swift"
            if [[ "${1:-}" == --dns-handoff ]]; then
                # Keep the DNSModel loop and replace only external I/O.
                sed -i '' -e 's/private let process: DNSProcess/private let process: DNSFixture/' \
                    -e 's/process = DNSProcess(protectedCore: environment.protectedCore)/process = DNSFixture()/' \
                    -e '/func reloadHosts()/,/^    }/s/guard !preview else/guard !preview, Self.fixtureNetwork == nil else/' \
                    -e 's/try await helper.dns(/try await process.dns(/g' \
                    -e 's/await MacDNS.verify(canary)/await process.verify(canary)/' "$work/DNSModel.swift"
                ! grep -Eq 'helper.dns\(|MacDNS.verify\(' "$work/DNSModel.swift" || exit 1
            fi
            cat >> "$work/DNSModel.swift" <<'SWIFT'

extension DNSModel {
    static var fixtureNetwork: DNSNetwork?
    func setTestProtectionError(_ message: String?) { protectionError = message }
    func setSystemHostsFixture(_ rows: [DNSHost]) {
        precondition(preview && task == nil)
        systemHosts = rows
    }
    func setQueryFixture(_ rows: [DNSRecord]) {
        precondition(preview && task == nil)
        records = rows
        size = rows.isEmpty ? 0 : 482
        trend = []
        guard !rows.isEmpty else { return }
        total = rows.count
        hits = rows.count(where: \.hit)
        let start = Date.now.addingTimeInterval(-118)
        for index in 0..<60 {
            let count = index % 17 == 9 ? 18 : index * 7 % 11
            trend.append((start.addingTimeInterval(Double(index * 2)), count))
        }
    }
    func simulateIndependent(_ active: Bool) {
        precondition(task == nil)
        running = active
        total = active ? 8 : 0
        hits = active ? 4 : 0
    }
}
SWIFT
            ;;
        Wayline/Features/DNS/DNSDiagnostics.swift)
            cp "$file" "$work/DNSDiagnostics.swift"
            cat >> "$work/DNSDiagnostics.swift" <<'SWIFT'

extension DNSDiagnostics {
    func testDetails(_ row: DNSRecord) -> some View { details(row) }

    init(model: DNSModel, examples: [DNSRecord], mode: DNSHTTPSMode, checks: [String: DNSProbeAttempt]) {
        self.init(model: model, domain: "example.org", create: { _ in preconditionFailure("Unexpected rule creation") })
        _kind = .init(initialValue: examples.first?.kind ?? "A")
        _rows = .init(initialValue: examples)
        _selected = .init(initialValue: examples.first?.id)
        precondition(https == .off)
        _https = .init(initialValue: mode)
        _checks = .init(initialValue: checks)
        _outletLabels = .init(initialValue: ["group": "示例策略组", "node": "示例节点 01"])
    }
}
SWIFT
            ;;
        Wayline/Navigation/MainWindow.swift)
            cp "$file" "$work/MainWindow.swift"
            printf '\nextension MainWindow { var testedModel: OverviewModel { model } }\n' >> "$work/MainWindow.swift" ;;
        *) sources+=("$work/$file") ;;
    esac
done < <(find Wayline -name '*.swift' | sort)

xcrun swiftc -package-name waylinekit -j 4 "${flags[@]}" -D DEBUG -D COMMAND_LINE_BUILD -module-name Wayline \
    "${sources[@]}" "$work"/*.swift "${objects[@]}" -o "$work/MenuSessionTests"
cp "$work"/Wayline/Resources/Flags/Flag-*.png "$work/"
cp "$work"/Wayline/Resources/Service-*.svg "$work/"
cp -R "$work/Wayline/Resources/Routing" "$work/"
cp "$work/Wayline/Resources/Icons/Personal/"*.svg "$work/"
if [[ "${1:-}" == --analysis || "${1:-}" == --overview || "${1:-}" == --dns-handoff || "${1:-}" == --software-update || "${1:-}" == --server-checks || -n "${WAYLINE_CAPTURE_PREVIEW:-}" ]]; then
    app="$work/UpdateTest.app/Contents"
    mkdir -p "$app/MacOS" "$app/Resources"
    cp -R "$work/Routing" "$app/Resources/"
    if [[ "${1:-}" == --analysis ]]; then cp "$work"/Wayline/Resources/Websites/Website-* "$app/Resources/"; fi
    cp "$work/Wayline/Resources/PublicSuffixList.txt" "$app/Resources/"
    if [[ "${1:-}" == --analysis || "${1:-}" == --overview || "${1:-}" == --server-checks ]]; then
        cp "$work"/Service-*.svg "$work"/Flag-*.png "$work"/ProfileDocument.svg "$app/Resources/"
    elif [[ -n "${WAYLINE_SERVER_PREVIEW:-}" ]]; then
        cp "$work"/Service-*.svg "$app/Resources/"
    fi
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
        if [[ "${1:-}" == --analysis && -n "${WAYLINE_ANALYSIS_PREVIEW:-}" ]]; then
            mkdir -p "$WAYLINE_ANALYSIS_PREVIEW/$language"
            WAYLINE_ANALYSIS_PREVIEW="$WAYLINE_ANALYSIS_PREVIEW/$language" "$app/MacOS/Wayline" "$1" -AppleLanguages "($language)"
        elif [[ "${1:-}" == --overview && -n "${WAYLINE_OVERVIEW_PREVIEW:-}" ]]; then
            mkdir -p "$WAYLINE_OVERVIEW_PREVIEW/$language"
            WAYLINE_OVERVIEW_PREVIEW="$WAYLINE_OVERVIEW_PREVIEW/$language" "$app/MacOS/Wayline" "$1" -AppleLanguages "($language)"
        elif [[ "${1:-}" == --server-checks && -n "${WAYLINE_SERVER_PREVIEW:-}" ]]; then
            mkdir -p "$WAYLINE_SERVER_PREVIEW/$language"
            WAYLINE_SERVER_PREVIEW="$WAYLINE_SERVER_PREVIEW/$language" "$app/MacOS/Wayline" "$1" -AppleLanguages "($language)"
        elif [[ "${1:-}" == --dns-handoff ]]; then
            /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$app/MacOS/Wayline" "$1" -AppleLanguages "($language)"
        elif [[ "${1:-}" == --analysis || "${1:-}" == --overview || "${1:-}" == --software-update || "${1:-}" == --server-checks ]]; then
            "$app/MacOS/Wayline" "$1" -AppleLanguages "($language)"
        fi
    done
    if [[ "${1:-}" == --analysis || "${1:-}" == --overview || "${1:-}" == --dns-handoff || "${1:-}" == --software-update || "${1:-}" == --server-checks ]]; then exit; fi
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
    # Sign an offline service update with a disposable key trusted only by this copy.
    python3 -B Tests/ServiceCandidate.py "$work" "$app/Contents/Resources/Routing"
    leaf="$(python3 -I Scripts/signing.py)"
    codesign --force --timestamp=none --sign "$leaf" "$app"
    python3 -I Tests/LocalApp.py "$app/Contents/MacOS/Wayline"
fi
