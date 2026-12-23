import Foundation

/// The dashboard supplies decimal megabytes per second.
public enum TrafficRate {
    public static func compact(_ megabytes: Double) -> String {
        guard megabytes.isFinite, megabytes >= 0 else { return "—" }
        var value = megabytes * 1_000_000
        for unit in ["B/s", "KB/s", "MB/s", "GB/s"] {
            if value < 999.5 {
                let format = unit == "B/s" || value >= 99.95 ? "%.0f" : "%.1f"
                return String(format: format, locale: Locale(identifier: "en_US_POSIX"), value) + " " + unit
            }
            value /= 1000
        }
        return "≥1 TB/s"
    }
}
