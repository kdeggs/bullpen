import Foundation

/// How amounts read for a person, the same in every client, log and message.
public enum Words {
    private static let english = Locale(identifier: "en_US")

    /// A time that is read at a glance: `0.4 s`, `40 s`, `1:12`, `2:05:09`.
    public static func clock(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds).rounded())
        if seconds > 0, seconds < 9.95 {
            return seconds.formatted(.number.precision(.fractionLength(0...1)).locale(english)) + " s"
        }
        let (hours, minutes, rest) = (whole / 3600, whole / 60 % 60, whole % 60)
        func two(_ number: Int) -> String { number < 10 ? "0\(number)" : "\(number)" }
        if hours > 0 { return "\(hours):\(two(minutes)):\(two(rest))" }
        return minutes > 0 ? "\(minutes):\(two(rest))" : "\(rest) s"
    }

    /// A time to plan with: `40 s`, `14 min`, `2 h 45 min`, `3 days`.
    public static func length(_ seconds: Double) -> String {
        let seconds = max(0, seconds)
        if seconds < 59.5 { return "\(Int(seconds.rounded())) s" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 48 * 60 {
            return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
        }
        return "\(Int((Double(minutes) / 60 / 24).rounded())) days"
    }

    /// Two ends that read the same are one amount.
    public static func range(_ least: Double, _ most: Double) -> String {
        let (low, high) = (length(least), length(most))
        return low == high ? low : "\(low) to \(high)"
    }

    /// Memory counts in steps of 1,024, as macOS does.
    public static func memory(_ bytes: Int64) -> String { amount(bytes, step: 1024) }
    /// Files and drives count in steps of 1,000, as Finder does.
    public static func disk(_ bytes: Int64) -> String { amount(bytes, step: 1000) }

    private static func amount(_ bytes: Int64, step: Double) -> String {
        var value = Double(bytes)
        var unit = 0
        let units = ["bytes", "KB", "MB", "GB", "TB", "PB"]
        while abs(value) >= step * 0.9995, unit < units.count - 1 {
            value /= step
            unit += 1
        }
        let digits = unit < 3 || value >= 10 ? 0 : 1
        return value.formatted(.number.precision(.fractionLength(0...digits)).locale(english)) + " "
            + units[unit]
    }

    public static func count(_ number: Int, _ one: String, _ many: String? = nil) -> String {
        number == 1 ? "1 \(one)" : "\(number.formatted(.number.locale(english))) \(many ?? one + "s")"
    }
}
