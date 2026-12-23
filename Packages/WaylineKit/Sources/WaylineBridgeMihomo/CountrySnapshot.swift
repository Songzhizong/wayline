import CryptoKit
import Foundation

/// In-memory bytes belong to the candidate, including a candidate held for rollback.
struct CountrySnapshot: Sendable {
    let data: Data
    let digest: Data

    init(_ data: Data) {
        self.data = data
        digest = Data(SHA256.hash(data: data))
    }

    var hex: String { digest.map { String(format: "%02x", $0) }.joined() }

    func stage(_ directory: URL, for process: Process) throws {
        try data.write(to: directory.appending(path: "country.snapshot"), options: .withoutOverwriting)
        process.environment?["WAYLINE_COUNTRY_SHA256"] = hex
    }
}
