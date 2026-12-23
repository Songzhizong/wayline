import Foundation
import WaylineApplication

struct ReleaseInfo: Sendable {
    let result: ReleaseCheck
    let notes: String?

    init(_ result: ReleaseCheck, notes: String? = nil) {
        self.result = result
        self.notes = notes
    }
}

enum WaylineReleases {
    static let page = URL(string: "https://github.com/Songzhizong/wayline/releases")!

    static var chip: String {
        #if arch(arm64)
        return "Apple-Silicon"
        #else
        var translated: Int32 = 0
        var size = MemoryLayout.size(ofValue: translated)
        let rosetta = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
        return rosetta ? "Apple-Silicon" : "Intel"
        #endif
    }

    static func check(_ version: String) async -> ReleaseInfo {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let url = URL(string: "https://api.github.com/repos/Songzhizong/wayline/releases/latest")!
        var request = URLRequest(url: url)
        request.setValue("Wayline", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return ReleaseInfo(.failed) }
            if http.statusCode == 403, http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                return ReleaseInfo(.rateLimited)
            }
            let result = ReleaseCheck.evaluate(local: version, status: http.statusCode, data: data, chip: chip)
            struct Notes: Decodable { let body: String? }
            let body = (try? JSONDecoder().decode(Notes.self, from: data))?.body
            let summary = body?.split(whereSeparator: \.isNewline).first {
                !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty
            }?.trimmingCharacters(in: CharacterSet(charactersIn: "-* "))
            return ReleaseInfo(result, notes: summary.map { String($0.prefix(180)) })
        } catch { return ReleaseInfo(.failed) }
    }
}
