import BullpenCore
import Darwin
import Foundation

/// Colors for a terminal window, and plain text everywhere else.
struct Style: Sendable {
    let isColored: Bool

    /// A pipe, a log or a file gets no colors, and `NO_COLOR` turns them off for everybody.
    static func usual(for file: Int32 = STDOUT_FILENO) -> Style {
        let environment = ProcessInfo.processInfo.environment
        return Style(
            isColored: isatty(file) == 1 && environment["NO_COLOR"] == nil && environment["TERM"] != "dumb")
    }

    private func paint(_ text: String, _ code: String) -> String {
        isColored && !text.isEmpty ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }
    func bold(_ text: String) -> String { paint(text, "1") }
    func dim(_ text: String) -> String { paint(text, "2") }
    func good(_ text: String) -> String { paint(text, "32") }
    func warn(_ text: String) -> String { paint(text, "33") }
    func bad(_ text: String) -> String { paint(text, "31") }

    /// A bar is a picture of a number that stands next to it.
    func bar(_ part: Double, width: Int) -> String {
        let filled = Int((min(1, max(0, part)) * Double(width)).rounded())
        return good(String(repeating: "█", count: filled))
            + dim(String(repeating: "░", count: width - filled))
    }

    /// One small column for each value. The tallest one is the largest.
    func columns(_ values: [Double], width: Int) -> String {
        let steps = Array("▁▂▃▄▅▆▇█")
        guard let most = values.max(), most > 0 else { return "" }
        return String(values.suffix(width).map { steps[min(7, Int($0 / most * 7.99))] })
    }
}

extension String {
    /// Filled up with spaces, never cut off.
    func padded(_ width: Int) -> String { self + String(repeating: " ", count: max(0, width - count)) }

    /// A path with `~` for the home folder.
    var tilde: String {
        let home = NSHomeDirectory()
        return self == home ? "~" : hasPrefix(home + "/") ? "~" + dropFirst(home.count) : self
    }
}

enum Clock {
    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    static func day(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let time = time(date)
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "yesterday at \(time)"
        }
        return "\(date.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
    }
}

/// Writes to the terminal. Results go to standard output, and everything about them to standard error.
enum Out {
    static func line(_ text: String = "") { write(text + "\n", to: STDOUT_FILENO) }
    static func aside(_ text: String) { write(text + "\n", to: STDERR_FILENO) }

    static func write(_ text: String, to file: Int32) { write(Data(text.utf8), to: file) }

    static func write(_ data: Data, to file: Int32) {
        var rest = Array(data)[...]
        while !rest.isEmpty {
            let count = rest.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                // Whoever read the results is gone, as with `bullpen status | head`. This ends the way every other
                // command does then. Remarks on the side mustn't end anything.
                if file == STDOUT_FILENO, errno == EPIPE { exit(128 + SIGPIPE) }
                return
            }
            rest = rest.dropFirst(count)
        }
    }
}
