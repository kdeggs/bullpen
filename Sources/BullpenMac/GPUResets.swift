import Foundation
import Synchronization

/// Times the GPU was reset, from the reports macOS writes.
///
/// macOS writes one report for each program that was using the GPU, so one reset can leave several.
public enum GPUResets {
    /// Where macOS puts reports. Only administrator accounts can read the shared folder.
    public static var folders: [URL] {
        [
            URL(filePath: "/Library/Logs/DiagnosticReports"),
            URL.homeDirectory.appending(path: "Library/Logs/DiagnosticReports"),
        ]
    }

    /// Oldest first. Reports from the same second count as one reset.
    ///
    /// Nil if a folder or report can't be read, because an empty list would say there were no resets. A folder that doesn't
    /// exist has no reports. macOS removes old reports, so this isn't a full history.
    public static func find(in folders: [URL] = folders) -> [Date]? {
        var seconds: Set<Int> = []
        do {
            for folder in folders {
                for name in try reports(in: folder) {
                    guard
                        let report = try unlessMissing({ try Data(contentsOf: folder.appending(path: name)) }
                        ),
                        // A report that is still being written is found the next time.
                        let time = time(of: report)
                    else { continue }
                    seconds.insert(Int(time.timeIntervalSince1970))
                }
            }
        } catch {
            return nil
        }
        return seconds.sorted().map { Date(timeIntervalSince1970: Double($0)) }
    }

    fileprivate static func reports(in folder: URL) throws -> [String] {
        let names = try unlessMissing {
            try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        }
        return (names ?? []).filter { $0.hasPrefix("gpuEvent-") && $0.hasSuffix(".ips") }
    }

    private static func unlessMissing<Value>(_ read: () throws -> Value) throws -> Value? {
        do { return try read() } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    /// A report is a line of JSON about the file, then JSON about the event, with its time in seconds since 1970.
    static func time(of report: Data) -> Date? {
        guard let lineEnd = report.firstIndex(of: UInt8(ascii: "\n")),
            let header = object(report[..<lineEnd]), header["bug_type"] as? String == "284",
            let event = object(report[lineEnd...]), let seconds = event["timestamp"] as? Double
        else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func object(_ json: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: json) as? [String: Any]
    }
}

/// Finds new GPU resets as they happen. macOS writes a report within a few seconds.
///
/// Each report is read once, so looking often costs little. A folder that can't be read is left out, because the other one
/// may still say something.
public final class GPUResetWatch: Sendable {
    private let folders: [URL]
    private let known = Mutex<[String: Date]>([:])

    public init(in folders: [URL] = GPUResets.folders) { self.folders = folders }

    /// Whether resets go unnoticed, because this account can't read the reports. Only administrators can.
    public var isBlind: Bool { folders.contains { (try? GPUResets.reports(in: $0)) == nil } }

    /// Every reset with a report that is still there, oldest first.
    public func resets() -> [Date] {
        var found: [String: Date] = [:]
        let before = known.withLock { $0 }
        for folder in folders {
            for name in (try? GPUResets.reports(in: folder)) ?? [] {
                let file = folder.appending(path: name)
                // One that isn't complete yet is read again the next time.
                found[file.path(percentEncoded: false)] =
                    before[file.path(percentEncoded: false)]
                    ?? (try? Data(contentsOf: file)).flatMap(GPUResets.time)
            }
        }
        known.withLock { $0 = found }
        return found.values.sorted()
    }
}
