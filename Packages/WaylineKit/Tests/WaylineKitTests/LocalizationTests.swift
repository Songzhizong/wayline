import Foundation
import Testing
@testable import WaylineBridgeMihomo
@testable import WaylineApplication

@Test func interfaceTranslationsShareKeysAndFormatArguments() throws {
    struct StringUnit: Decodable { let value: String }
    struct Localization: Decodable { let stringUnit: StringUnit }
    struct Entry: Decodable { let localizations: [String: Localization] }
    struct Catalog: Decodable { let sourceLanguage: String, strings: [String: Entry] }

    let root = URL(fileURLWithPath: #filePath + "/../../../../../").standardizedFileURL
    let resources = root.appending(path: "Wayline/Resources")
    let urls = try FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "xcstrings" }
    let specifier = try NSRegularExpression(pattern: #"%%|%[-+.0-9]*(?:ll|l|z)?[@diufg]"#)
    func arguments(_ text: String) -> [String] {
        specifier.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .map { (text as NSString).substring(with: $0.range) }
    }

    var catalogs = [String: Catalog]()
    for url in urls {
        let table = url.deletingPathExtension().lastPathComponent
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
        catalogs[table] = catalog
        #expect(catalog.sourceLanguage == "en")
        for (key, entry) in catalog.strings {
            let english = try #require(entry.localizations["en"]?.stringUnit.value, "Missing English in \(table) for \(key)")
            let chinese = try #require(entry.localizations["zh-Hans"]?.stringUnit.value, "Missing Chinese in \(table) for \(key)")
            #expect(arguments(english) == arguments(chinese), "Format differs in \(table) for \(key)")
            if key.contains("%") {
                #expect(arguments(key) == arguments(english), "Format differs from literal key \(key)")
            }
        }
    }

    func value(_ key: String, in table: String, _ language: String) -> String? {
        catalogs[table]?.strings[key]?.localizations[language]?.stringUnit.value
    }
    for reason in TUNProbeDiagnostic.Reason.allCases {
        for language in ["en", "zh-Hans"] {
            let text = try #require(value("TUN.probe." + reason.rawValue, in: "Runtime", language))
            #expect(!text.isEmpty)
        }
    }
    for reason in TUNStartupFailure.allCases {
        let key = "TUN." + reason.rawValue
        if TUNStartupFailure.routeReasons.contains(reason) {
            for language in ["en", "zh-Hans"] {
                let text = try #require(value(key, in: "Runtime", language))
                #expect(!text.isEmpty && !text.contains("第一条") && !text.contains("first IPv4"))
            }
            continue
        }
        #expect(value(key, in: "Runtime", "en")?.hasPrefix("TUN startup failed") == true)
        #expect(value(key, in: "Runtime", "zh-Hans")?.hasPrefix("TUN 启动失败") == true)
    }
    #expect(value("启动本地代理", in: "Localizable", "en") == "Start Local Proxy")
    #expect(value("启动本地代理", in: "Localizable", "zh-Hans") == "启动本地代理")
    #expect(value("navigation.proxies", in: "Navigation", "en") == "Proxies")
    #expect(value("connection.result.proxy", in: "Connections", "en") == "Proxied")
    #expect(value("navigation.proxies", in: "Navigation", "zh-Hans") == "代理")
    #expect(value("connection.result.proxy", in: "Connections", "zh-Hans") == "代理")
    #expect(value("暂无订阅", in: "Subscriptions", "en") == "No Subscriptions")
    #expect(value("navigation.profiles", in: "Navigation", "en") == "Subscriptions")
    #expect(value("navigation.profiles", in: "Navigation", "zh-Hans") == "订阅")
}

@Test func dynamicLabelsPreferTheirFeatureAndFallBackToSharedStrings() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let resources = folder.appending(path: "en.lproj")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let tables = ["Settings": ["DNS": "DNS"], "Localizable": ["DNS": "Shared label", "取消": "Cancel"]]
    for (name, labels) in tables {
        let data = try PropertyListSerialization.data(fromPropertyList: labels, format: .binary, options: 0)
        try data.write(to: resources.appending(path: "\(name).strings"))
    }
    let bundle = try #require(Bundle(url: resources))
    #expect(bundle.localizedLabel("DNS", table: "Settings") == "DNS")
    #expect(bundle.localizedLabel("取消", table: "Settings") == "Cancel")
    #expect(bundle.localizedLabel("Untranslated", table: "Settings") == "Untranslated")
}

@Test func dnsRecordsPreserveUserNamesAndOlderRecordsWithoutRuleOrigin() throws {
    func record(builtin: Bool?, rule: String = "内网保护") throws -> DNSRecord {
        var fields: [String: Any] = [
            "Name": "example.org", "Kind": "A", "Rule": rule, "Source": "专用 DNS",
            "Route": "direct", "Transport": "UDP", "Status": "NOERROR", "Address": "",
            "MS": 1, "Time": 0, "TTL": 0, "Hit": false
        ]
        fields["BuiltinRule"] = builtin
        return try JSONDecoder().decode(DNSRecord.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    let builtin = try record(builtin: true)
    #expect(builtin.ruleTitle == String(localized: "内网保护", table: "DNS"))
    #expect(builtin.sourceTitle == String(localized: "专用 DNS", table: "DNS"))
    for origin: Bool? in [false, nil] {
        let custom = try record(builtin: origin)
        #expect(custom.ruleTitle == "内网保护")
        #expect(custom.sourceTitle == "专用 DNS")
    }
    #expect(try record(builtin: true, rule: "Future policy").ruleTitle == "Future policy")
    #expect(DNSRecord.statusTitle("NXDOMAIN") == "NXDOMAIN")
}
