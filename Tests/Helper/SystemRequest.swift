import Foundation
import CryptoKit
import os

// Opt-in only. Use URLSession's default system proxy resolution, no proxy override.
final class Probe: NSObject, URLSessionTaskDelegate, Sendable {
    let proxied = OSAllocatedUnfairLock(initialState: false)
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didFinishCollecting metrics: URLSessionTaskMetrics) {
        let proxied = metrics.transactionMetrics.last?.isProxyConnection == true
        self.proxied.withLock { $0 = proxied }
    }
}

@main enum SystemRequest {
    static func main() async {
        guard CommandLine.arguments.dropFirst() == ["--live"],
              let text = ProcessInfo.processInfo.environment["WAYLINE_TEST_URL"],
              let url = URL(string: text), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil,
              let expected = ProcessInfo.processInfo.environment["WAYLINE_TEST_SHA256"],
              expected.count == 64, expected.allSatisfy(\.isHexDigit) else {
            print("仅在实机验收授权后使用 --live 并设置 HTTPS 测试地址及预期 SHA-256。")
            exit(64)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 20
        config.urlCache = nil
        let delegate = Probe()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let passed = await withCheckedContinuation { callback in
            let task = session.dataTask(with: url) { data, response, error in
                guard error == nil, let data, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    callback.resume(returning: false)
                    return
                }
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                callback.resume(returning: digest == expected.lowercased())
            }
            task.resume()
        }
        session.finishTasksAndInvalidate()
        guard passed else { print("请求或响应摘要核验失败。"); exit(1) }
        guard delegate.proxied.withLock({ $0 }) else {
            print("响应摘要匹配，但客户端未确认使用代理。")
            exit(2)
        }
        print("URLSession 报告经过代理，HTTPS 响应摘要匹配。请对照 Wayline 连接记录的时间、目标及出口。")
    }
}
