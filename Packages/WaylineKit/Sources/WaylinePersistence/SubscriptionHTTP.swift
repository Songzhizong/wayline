import Foundation
import WaylineApplication
import WaylineDomain
import Yams

struct SubscriptionPayload: Sendable {
    static let byteLimit = 10 * 1024 * 1024
    let data: Data
    var usage: Subscription.Usage?
    var expiry: Date?
    let title: String?

    private static func safeTitle(_ value: String?) -> String? {
        guard let name = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              (1...80).contains(name.count), !name.contains(where: { "/\\?#=&".contains($0) }),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return name
    }

    private static func suggestedTitle(_ response: HTTPURLResponse?) -> String? {
        var title = response?.value(forHTTPHeaderField: "Profile-Title")
        if let raw = title, raw.lowercased().hasPrefix("base64:") {
            title = Data(base64Encoded: String(raw.dropFirst(7))).flatMap { String(data: $0, encoding: .utf8) }
        }
        if let name = safeTitle(title) { return name }
        // Only use a filename provided by the server, never a URL path component.
        guard let disposition = response?.value(forHTTPHeaderField: "Content-Disposition"),
              disposition.lowercased().contains("filename"),
              let neutral = URL(string: "https://example.invalid/"),
              let file = HTTPURLResponse(url: neutral, statusCode: 200, httpVersion: nil,
                  headerFields: ["Content-Disposition": disposition])?.suggestedFilename,
              ["yaml", "yml"].contains((file as NSString).pathExtension.lowercased()) else { return nil }
        return safeTitle((file as NSString).deletingPathExtension)
    }

    init(data: Data, userInfo: String? = nil, response: HTTPURLResponse? = nil) {
        title = Self.suggestedTitle(response).flatMap { safeSourceName($0, address: response?.url, automatic: true) ? $0 : nil }
        self.data = data
        var fields = [String: UInt64]()
        for pair in (userInfo ?? "").split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { fields[parts[0].lowercased()] = UInt64(parts[1]) }
        }
        if let total = fields["total"], total > 0, fields["upload"] != nil || fields["download"] != nil {
            let used = Double(fields["upload"] ?? 0) + Double(fields["download"] ?? 0)
            let gib = 1_073_741_824.0
            usage = .init(used / gib, of: Double(total) / gib,
                          upload: fields["upload"].map { Double($0) / gib },
                          download: fields["download"].map { Double($0) / gib })
        }
        if let seconds = fields["expire"], seconds > 0, seconds < 253402300800 {
            expiry = Date(timeIntervalSince1970: Double(seconds))
        }
    }

    @discardableResult func validate(allowEmpty: Bool = false) throws -> Node {
        guard let text = String(data: data, encoding: .utf8),
              let parsed = try? Yams.compose(yaml: text) else { throw Subscription.Failure.invalid }
        let root = try text.contains("<<") || (text.contains("&") && text.contains("*")) ? SourceYAML.expanded(parsed) : parsed
        guard let mapping = root.mapping else {
            throw Subscription.Failure.invalid
        }
        var found = false
        var sections = Set<ResourceKind>()
        for (key, value) in mapping {
            if let field = key.string, let kind = ResourceKind(rawValue: field), !sections.insert(kind).inserted {
                throw Subscription.Failure.invalid
            }
            switch key.string {
            case "proxies", "proxy-groups":
                guard let list = value.sequence, list.allSatisfy({
                    $0["name"]?.string?.isEmpty == false && $0["type"]?.string?.isEmpty == false
                }) else { throw Subscription.Failure.invalid }
                found = found || !list.isEmpty
            case "rules":
                guard let list = value.sequence, list.allSatisfy({ $0.string?.isEmpty == false }) else {
                    throw Subscription.Failure.invalid
                }
                found = found || !list.isEmpty
            case "proxy-providers", "rule-providers", "sub-rules":
                guard let entries = value.mapping else { throw Subscription.Failure.invalid }
                found = found || !entries.isEmpty
            default: continue
            }
        }
        guard found || (allowEmpty && !sections.isEmpty) else { throw Subscription.Failure.invalid }
        return root
    }
}

private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
    let redirects: Bool
    init(redirects: Bool) { self.redirects = redirects }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard redirects, let url = request.url, subscriptionURL(url.absoluteString) != nil,
              url.scheme == "https" || response.url?.scheme == "http" else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum SubscriptionHTTP {
    static func download(_ url: URL) async throws -> SubscriptionPayload {
        try await download(url, providerHeaders: nil)
    }

    static func download(_ url: URL, providerHeaders: [NodeHeader]?) async throws -> SubscriptionPayload {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 60
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("clash.meta/Wayline", forHTTPHeaderField: "User-Agent")
        if let providerHeaders {
            for field in providerHeaders {
                guard !["host", "connection", "content-length", "transfer-encoding", "proxy-authorization", "upgrade"].contains(field.name.lowercased()) else {
                    throw Subscription.Failure.invalid
                }
                request.addValue(field.value, forHTTPHeaderField: field.name)
            }
        }
        let (bytes, response) = try await session.bytes(for: request, delegate: RedirectPolicy(redirects: providerHeaders == nil))
        guard let http = response as? HTTPURLResponse else { throw Subscription.Failure.network }
        if (300..<400).contains(http.statusCode) { throw Subscription.Failure.insecureRedirect }
        guard http.statusCode == 200 else { throw Subscription.Failure.http(http.statusCode) }
        let limit = SubscriptionPayload.byteLimit
        guard http.expectedContentLength <= limit else { throw Subscription.Failure.tooLarge }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < limit else { throw Subscription.Failure.tooLarge }
            data.append(byte)
        }
        return SubscriptionPayload(data: data, userInfo: http.value(forHTTPHeaderField: "Subscription-Userinfo"), response: http)
    }
}
