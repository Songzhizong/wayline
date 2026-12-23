import Foundation

extension AppSettings {
    public struct Appearance: Codable, Equatable, Sendable {
        public enum Scheme: String, Codable, Sendable { case system, light, dark }
        public enum Scale: String, Codable, Sendable { case automatic, kilo, mega }

        public var scheme = Scheme.system
        public var reduceTransparency = false
        public var scale = Scale.automatic
        public var bits = false
        public var showsCat = true
        public var showsRates = true
        public var singleLine = false
        public var refreshSeconds = 1
        public var hideStoppedRates = true
        public var showsNode = false
        public var showsMode = false
        public init() {}

        public mutating func normalize() {
            if ![1, 2, 5].contains(refreshSeconds) { refreshSeconds = 1 }
        }

        /// Keep the menu bar stable during background traffic. Use a larger
        /// unit when a fixed unit would require five or more integer digits.
        public func menuRate(_ megabytes: Double) -> String {
            guard megabytes.isFinite, megabytes >= 0 else { return "—" }
            let value = megabytes * (bits ? 8 : 1)
            if scale == .automatic && value < 1 {
                return String(Int(value * 1000)) + (bits ? "Kb/s" : "KB/s")
            }
            var display = self
            if (scale == .kilo && value >= 9.9995) || (scale == .mega && value >= 9999.5) {
                display.scale = .automatic
            }
            return display.rate(megabytes).replacingOccurrences(of: " ", with: "")
        }

        public func rate(_ megabytes: Double, axis: Bool = false) -> String {
            guard megabytes.isFinite, megabytes >= 0 else { return "—" }
            let value = megabytes * (bits ? 8 : 1)
            if scale == .automatic && !axis {
                let text = TrafficRate.compact(value)
                return bits ? text.replacingOccurrences(of: "B/s", with: "b/s") : text
            }
            let scaled = scale == .kilo ? value * 1000 : value
            let format = axis || scaled >= 100 ? "%.0f" : "%.1f"
            let number = String(format: format, locale: Locale(identifier: "en_US_POSIX"), scaled)
            return number + (scale == .kilo ? " K" : " M") + (bits ? "b/s" : "B/s")
        }
    }
}
