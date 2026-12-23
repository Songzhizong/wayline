import Foundation
import WaylineApplication

enum WaylineReleases {
    static let page = URL(string: "https://github.com/Songzhizong/wayline/releases")!

    static func check(_ version: String) async -> ReleaseCheck {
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
            guard let http = response as? HTTPURLResponse else { return .failed }
            if http.statusCode == 403, http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                return .rateLimited
            }
            #if arch(arm64)
            let chip = "Apple-Silicon"
            #else
            var translated: Int32 = 0
            var size = MemoryLayout.size(ofValue: translated)
            let rosetta = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0 && translated == 1
            let chip = rosetta ? "Apple-Silicon" : "Intel"
            #endif
            return ReleaseCheck.evaluate(local: version, status: http.statusCode, data: data, chip: chip)
        } catch { return .failed }
    }
}
