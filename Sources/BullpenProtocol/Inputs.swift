import Foundation

/// A file that a job reads, as it was when the job was submitted. Nobody reads its contents for this.
public struct InputFile: Codable, Hashable, Sendable {
    /// How many a job can have.
    public static let most = 100

    /// Its absolute path.
    public var file: String
    public var bytes: Int64
    public var modifiedAt: Date
    /// The number of the file on its drive. Many programs save into a new file, which has another one.
    public var inode: UInt64

    public init(file: String, bytes: Int64, modifiedAt: Date, inode: UInt64) {
        self.file = file
        self.bytes = bytes
        self.modifiedAt = modifiedAt
        self.inode = inode
    }

    /// Whether nobody has saved the file in between. Messages have times to the second.
    public func isSame(as other: InputFile) -> Bool {
        bytes == other.bytes && inode == other.inode
            && abs(modifiedAt.timeIntervalSince(other.modifiedAt)) < 1
    }
}

/// A file that wasn't the same any more when its job started. Its contents may still be.
public struct FileChange: Codable, Hashable, Sendable {
    public var file: String
    /// When the version was saved that the job started with. Missing if the file was gone.
    public var savedAt: Date?

    public init(file: String, savedAt: Date?) {
        self.file = file
        self.savedAt = savedAt
    }

    public var name: String { (file as NSString).lastPathComponent }
}

extension Reading {
    /// What happened to files while their job was waiting, as lines of a log. Those that were saved again come first.
    ///
    /// - Parameter start: What comes before "the newer version" in the sentence after them, such as "The job started with".
    public static func changes(
        _ changes: [FileChange], since submitted: Date, start: String? = nil
    ) -> [String] {
        lines(changes, since: submitted, start: start) { change in
            guard let saved = change.savedAt else { return gone(change) }
            return saved > submitted
                ? "\(change.name) was saved again while the job was waiting" : isOther(change)
        }
    }

    /// The same with its times, for somebody who looks at the job later.
    public static func changes(of job: JobReport, start: String, now: Date = Date()) -> [String] {
        func at(_ date: Date) -> String {
            Calendar.current.isDate(date, inSameDayAs: now) ? "at \(time(date))" : day(date, now: now)
        }
        return lines(job.details?.filesChanged ?? [], since: job.addedAt, start: start) { change in
            guard let saved = change.savedAt else { return gone(change) }
            let (again, added) = (at(saved), at(job.addedAt))
            return saved > job.addedAt
                ? again == added
                    ? "\(change.name) was saved again after the job was added \(added)"
                    : "\(change.name) was saved \(again), after the job was added \(added)"
                : "\(isOther(change)). It was last saved \(at(saved))"
        }
    }

    /// Files that couldn't be looked at before the start.
    public static func unknown(_ files: [String]) -> String? {
        guard let first = files.first else { return nil }
        let what = files.count == 1 ? (first as NSString).lastPathComponent : "\(files.count) files"
        return "Bullpen couldn't check whether \(what) \(files.count == 1 ? "was" : "were") saved again"
    }

    private static func gone(_ change: FileChange) -> String {
        "\(change.name) was no longer there when the job started"
    }
    /// Such as one that came from a backup, so its time doesn't say when it got there.
    private static func isOther(_ change: FileChange) -> String {
        "\(change.name) isn't the same file as when the job was submitted"
    }

    /// Nobody reads a hundred lines. The report of the job has every file.
    private static func lines(
        _ changes: [FileChange], since submitted: Date, start: String?, _ words: (FileChange) -> String
    ) -> [String] {
        func isNewer(_ change: FileChange) -> Bool { change.savedAt.map { $0 > submitted } ?? false }
        let newer = changes.filter(isNewer)
        let sorted = newer + changes.filter { !isNewer($0) }
        let shown = sorted.count > 4 ? 3 : sorted.count
        var lines = sorted.prefix(shown).map(words)
        if let start, !newer.isEmpty {
            lines[min(newer.count, shown) - 1] += ". \(start) the newer version\(newer.count == 1 ? "" : "s")"
        }
        if shown < sorted.count {
            lines.append("\(sorted.count - shown) more files weren't the same any more")
        }
        return lines
    }
}
