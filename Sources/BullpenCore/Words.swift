import Foundation

/// How amounts read for a person, the same in every client, log and message.
public enum Words {
    private static let english = Locale(identifier: "en_US")

    /// A time that is read at a glance: `0.4 s`, `40 s`, `1:12`, `2:05:09`.
    public static func clock(_ seconds: Double) -> String {
        let seconds = sensible(seconds)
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
        let seconds = sensible(seconds)
        if seconds > 0, seconds < 0.95 { return "under 1 s" }
        if seconds < 59.5 { return "\(Int(seconds.rounded())) s" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 48 * 60 {
            return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
        }
        return "\(Int((Double(minutes) / 60 / 24).rounded())) days"
    }

    /// Any number can come from outside, and none of them may stop the program.
    private static func sensible(_ seconds: Double) -> Double {
        seconds.isFinite ? min(max(0, seconds), 1e12) : 0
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

/// Amounts the way people type them.
public enum TypedAmount {
    /// `12GB`, `1.5 TB` or `800MB`.
    public static func bytes(_ text: String, step: Double) -> Int64? {
        guard let match = text.lowercased().wholeMatch(of: /(\d+(?:\.\d+)?)\s*(mb|gb|tb)/),
            let number = Double(match.1)
        else { return nil }
        let sizes = ["mb": step * step, "gb": step * step * step, "tb": step * step * step * step]
        let bytes = number * (sizes[String(match.2)] ?? 0)
        return bytes < 1e18 ? Int64(bytes.rounded()) : nil
    }

    /// The way `bytes` reads it back, without losing anything.
    public static func text(_ bytes: Int64, step: Int64) -> String {
        for (unit, size) in [
            ("TB", step * step * step * step), ("GB", step * step * step), ("MB", step * step),
        ] {
            if bytes % size == 0, bytes >= size || unit == "GB" && bytes == 0 {
                return "\(bytes / size)\(unit)"
            }
        }
        let megabytes = Double(bytes) / Double(step * step)
        return
            "\(megabytes.formatted(.number.precision(.fractionLength(0...6)).grouping(.never).locale(Locale(identifier: "en_US"))))MB"
    }

    /// `90s`, `9m`, `1h` or `1h30m`.
    public static func seconds(_ text: String) -> Double? {
        guard
            let match = text.lowercased().replacing(" ", with: "")
                .wholeMatch(of: /(?:(\d+(?:\.\d+)?)h)?(?:(\d+(?:\.\d+)?)m(?:in)?)?(?:(\d+(?:\.\d+)?)s)?/),
            match.1 != nil || match.2 != nil || match.3 != nil
        else { return nil }
        func part(_ text: Substring?) -> Double { text.flatMap { Double($0) } ?? 0 }
        let seconds = part(match.1) * 3600 + part(match.2) * 60 + part(match.3)
        // Longer than anybody means.
        return seconds < 1e9 ? seconds : nil
    }
}
