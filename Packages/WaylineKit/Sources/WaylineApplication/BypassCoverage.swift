import Network
import Foundation

/// Compare validated settings only. Never resolve hostnames or infer LAN membership.
public struct BypassCoverage {
    private typealias Span = ClosedRange<UInt128>
    private var full = 0
    private var partial = 0

    public struct Match: Identifiable {
        public let address: String
        public let fullyCovered: Bool
        public var id: String { address }
    }

    public private(set) var matches = [Match]()
    private var exclusions = [(address: String, span: Span)]()

    /// Keep the original prefixes separate from the union. Resolve only the selected row.
    public func exclusions(for match: Match) -> [String] {
        let ipv6 = match.address.contains(":")
        guard let target = Self.span(match.address, ipv6: ipv6) else { return [] }
        return exclusions.compactMap {
            $0.address.contains(":") == ipv6 && $0.span.overlaps(target) ? $0.address : nil
        }
    }

    init(entries: [String], excluded: [String], ipv6Enabled: Bool, includeMatches: Bool = false) {
        var results = [Int: Bool]()
        for ipv6 in [false, true] where !ipv6 || ipv6Enabled {
            let ranges = excluded.compactMap { entry -> Span? in
                guard let span = Self.span(entry, ipv6: ipv6) else { return nil }
                if includeMatches { exclusions.append((entry, span)) }
                return span
            }
                .sorted { $0.lowerBound < $1.lowerBound }
            guard !ranges.isEmpty else { continue }

            // Adjacent exclusions can jointly cover a larger prefix.
            var merged = [Span]()
            for range in ranges {
                if let last = merged.last,
                   range.lowerBound <= last.upperBound || range.lowerBound == last.upperBound + 1 {
                    merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
                } else {
                    merged.append(range)
                }
            }

            // Only the first interval that reaches the entry can fully cover it.
            var index = 0
            let targets = entries.indices.compactMap { offset in
                Self.span(entries[offset], ipv6: ipv6).map { (offset, $0) }
            }.sorted { $0.1.lowerBound < $1.1.lowerBound }
            for (offset, target) in targets {
                while index < merged.count && merged[index].upperBound < target.lowerBound { index += 1 }
                guard index < merged.count else { break }
                let range = merged[index]
                guard range.overlaps(target) else { continue }
                let covered = range.lowerBound <= target.lowerBound && range.upperBound >= target.upperBound
                if includeMatches { results[offset] = covered }
                if covered {
                    full += 1
                } else {
                    partial += 1
                }
            }
        }
        if includeMatches {
            matches = entries.indices.compactMap { offset in
                results[offset].map { Match(address: entries[offset], fullyCovered: $0) }
            }
        }
    }

    /// Find a complete token in the live editor. TUN validation normalizes IPv6 spelling.
    public static func sourceRange(of address: String, in text: String, excluded: Bool) -> Range<String.Index>? {
        for token in text.split(whereSeparator: { $0.isWhitespace || (!excluded && ",;，；".contains($0)) }) {
            if token == address { return token.startIndex..<token.endIndex }
            if excluded, let slash = token.firstIndex(of: "/"),
               let prefix = Int(token[token.index(after: slash)...]) {
                let host = String(token[..<slash])
                let canonical = IPv6Address(host)?.debugDescription ?? IPv4Address(host)?.debugDescription
                if let canonical, "\(canonical)/\(prefix)" == address {
                    return token.startIndex..<token.endIndex
                }
            }
        }
        return nil
    }

    private static func span(_ entry: String, ipv6: Bool) -> Span? {
        guard entry.contains(":") == ipv6 else { return nil }
        let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
        let host = String(parts[0])
        guard let bytes = ipv6 ? IPv6Address(host)?.rawValue : IPv4Address(host)?.rawValue else { return nil }
        let width = bytes.count * 8
        guard let prefix = parts.count == 1 ? width : Int(parts[1]), (0...width).contains(prefix) else { return nil }
        let address = bytes.reduce(UInt128.zero) { ($0 << 8) | UInt128($1) }
        let hostMask = UInt128.max >> (128 - (width - prefix))
        return (address & ~hostMask)...(address | hostMask)
    }

    var detail: String? {
        var counts = [String]()
        if full > 0 { counts.append(String(localized: "\(full) 项被完全覆盖", table: "Settings")) }
        if partial > 0 { counts.append(String(localized: "\(partial) 项部分重叠", table: "Settings")) }
        guard !counts.isEmpty else { return nil }
        return String(localized: "共用列表中，", table: "Settings") + counts.joined(separator: "，") +
            String(localized: "。落在 TUN 排除网段内的地址不进入 TUN，系统代理例外不受影响。", table: "Settings")
    }
}
