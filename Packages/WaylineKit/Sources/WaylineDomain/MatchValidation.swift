import Network

enum MatchValidation {
    static func cidr(_ value: String) -> String? {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let bits = decimal(parts[1]), !parts[0].contains("%"),
              !parts[0].contains("\0"),
              (bits <= 32 && IPv4Address(String(parts[0])) != nil) ||
              (bits <= 128 && IPv6Address(String(parts[0])) != nil) else {
            return String(localized: "请输入有效的 IPv4 或 IPv6 地址和位数，例如 192.0.2.0/24。", table: "Rules")
        }
        return nil
    }

    static func ranges(_ value: String, limit: Int) -> String? {
        let ranges = value.split(separator: "/", omittingEmptySubsequences: false)
        guard ranges.count <= 28 else { return String(localized: "最多支持 28 段范围。", table: "Rules") }
        for range in ranges {
            let ends = range.split(separator: "-", omittingEmptySubsequences: false)
            guard ends.count <= 2, let low = decimal(ends[0]), let high = decimal(ends[ends.count - 1]),
                  low <= high, high <= limit else { return String(localized: "请输入 0–\(limit) 内的数字或升序范围，多段用 / 分隔。", table: "Rules") }
        }
        return nil
    }

    static func decimal(_ text: Substring) -> Int? {
        text.utf8.allSatisfy { (48...57).contains($0) } ? Int(text) : nil
    }
}
