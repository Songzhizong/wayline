import Foundation
import Testing
import WaylineApplication
import WaylineDomain

@MainActor struct DiagnosticReportTests {
    func report(_ journal: LogJournal, _ source: ConfigurationCatalog? = nil) -> String {
        DiagnosticReport(events: journal.events, source: source, groups: [:], settings: .init(),
                         selected: .rule, running: nil, systemProxy: false, tun: false, dns: false,
                         coreVersion: "v1.19.36").text
    }

    @Test func diagnosticReportPrivacy() throws {
        let doc = try compilationDocument("""
        proxy-providers:
          PrivatePool: {type: http, url: 'https://example.org/secret?token=example'}
        proxy-groups:
          - {name: PrivateGroup, type: select, include-all: true, filter: '^Hidden'}
        rules: ['MATCH,PrivateGroup']
        """)
        let log = LogJournal()
        let id = UUID()
        log.record(.updateFailed, operation: id, reason: .http(403), resource: id, preferences: .init())
        log.append("example.org:443", .connection, level: .error, preferences: .init())
        for message in ["[Provider] HTTP 502", "[Provider] HTTP 503 private", "[TCP] example.org:443: i/o timeout",
                        "user@example.org", "PrivatePool", "[Provider] file_read\nPrivateGroup", "c2VjcmV0", "token=hidden"] {
            log.recordMihomo(message, level: .warning, preferences: .init())
        }
        let snapshot = report(log, .init(doc, label: "PrivateLabel"))
        for hidden in ["example", "443", "Private", "Hidden", "secret", "c2VjcmV0", "503", id.uuidString, doc.id.uuidString] {
            #expect(!snapshot.localizedCaseInsensitiveContains(hidden))
        }
        for expected in ["HTTP 403", "HTTP 502", "i/o timeout", "include-all on", "filter on", "proxy-providers 1"] {
            #expect(snapshot.contains(expected))
        }
    }

    @Test func reportUsesEnglishIdentifiers() {
        let log = LogJournal()
        log.record(.updateFailed, operation: UUID(), reason: .timeout, preferences: .init())
        log.recordMihomo("[TCP] SSH login failed", level: .error, preferences: .init())
        log.append("正在准备本地代理", .system, report: "proxyStarting", preferences: .init())
        let text = report(log)
        for field in ["Selected mode  rule", "Session timeline", "updateFailed · timeout",
                      "[core · error · connection] ssh_login_failed", "proxyStarting"] {
            #expect(text.contains(field))
        }
        #expect(!text.contains(where: { $0.isLetter && !$0.isASCII }))
    }

    @Test func failedApplyKeepsEvidenceAfterRecovery() async {
        let log = LogJournal()
        let trace = RuntimeTrace()
        let profile = UUID(), previous = UUID(), operation = UUID()
        await RuntimeTrace.$current.withValue(trace) {
            await Task {
                RuntimeTrace.current?.record("coreProcessLaunched")
                RuntimeTrace.current?.startupFailure(code: "provider_failed", providers: [
                    "[Provider] P1 cache_missing", "[Provider] P1 download_started configured_proxy direct",
                    "[Provider] P1 failed HTTP 503", "[Provider] P1 members 0 group G2 Selector members 0 fallback Reject",
                    "[Provider] P2 failed HTTP 403 https://example.org", "[Provider] P3 failed content\nsecret"
                ])
            }.value
        }
        let state = DiagnosticState(selected: profile, verified: previous, mode: .global, lastMode: .rule,
                                    system: true, tun: false, dns: true)
        log.append("应用失败", .configuration, level: .error, operation: operation,
                   report: "configurationApplyFailed", state: state, trace: trace, preferences: .init())
        log.append("恢复", .configuration, report: "previousConfigurationActive", preferences: .init())
        log.recordMihomo("[Provider] P4 cache_hit", level: .info, preferences: .init())
        log.recordMihomo("[Provider] P5 failed content private", level: .error, preferences: .init())
        let result = report(log)
        for expected in ["Selected C1 (global) · last verified C2 (rule)", "Apply #1", "coreProcessLaunched",
                         "cache_missing", "configured_proxy direct", "HTTP 503", "G2 Selector members 0 fallback Reject",
                         "coreRejected · provider_failed", "previousConfigurationActive", "P4 cache_hit"] {
            #expect(result.contains(expected))
        }
        for hidden in [profile.uuidString, previous.uuidString, operation.uuidString, "403", "secret", "example.org", "P5"] {
            #expect(!result.contains(hidden))
        }
        log.clear()
        #expect(!report(log).contains("provider_failed"))
    }

    @Test func diagnosticReportSessionBounds() {
        let log = LogJournal(capacity: 2)
        log.recordMihomo("[Provider] HTTP 402", level: .warning, preferences: .init())
        log.append("启动", .system, date: .distantPast, report: "starting", preferences: .init())
        log.append("失败", .system, level: .error, date: Date.distantPast.addingTimeInterval(2),
                   report: "failed", code: "provider_failed", preferences: .init())
        let frozen = report(log)
        log.clear()
        #expect(!frozen.contains("402"))
        #expect(frozen.contains("+2.000s"))
        #expect(frozen.contains("provider_failed"))
        #expect(!report(log).contains("provider_failed"))
        #expect(report(log).contains("Wayline Diagnostics"))
    }
}
