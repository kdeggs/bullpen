import BullpenCore
import Darwin
import Foundation

/// An image that a script has named for its job. Bullpen keeps a small copy, because the file may change or go.
public struct JobImage: Codable, Hashable, Sendable {
    public var file: String
    /// The small copy, a JPEG or PNG file.
    public var copyFile: String
    /// Of the file, in pixels.
    public var width: Int
    public var height: Int
    /// When it was named.
    public var at: Date
    /// The size of the file then, and when it was last saved.
    public var bytes: Int64
    public var modifiedAt: Date

    public init(
        file: String, copyFile: String, width: Int, height: Int, at: Date, bytes: Int64, modifiedAt: Date
    ) {
        self.file = file
        self.copyFile = copyFile
        self.width = width
        self.height = height
        self.at = at
        self.bytes = bytes
        self.modifiedAt = modifiedAt
    }

    public enum Original: Sendable {
        case same, replaced, gone
        /// It can't be looked at, such as in a folder that this program may not open.
        case unknown
    }
    /// What became of the file since it was named. This waits for its drive.
    public func original() -> Original {
        guard let now = Self.look(at: file) else {
            return [ENOENT, ENOTDIR].contains(errno) ? .gone : .unknown
        }
        // Messages have times to the second.
        return now.bytes == bytes && abs(now.modifiedAt.timeIntervalSince(modifiedAt)) < 1 ? .same : .replaced
    }

    /// The size of a file, and when it was last saved. If there is none, `errno` says why.
    public static func look(at file: String) -> (bytes: Int64, modifiedAt: Date)? {
        var info = stat()
        guard stat(file, &info) == 0 else { return nil }
        let saved = info.st_mtimespec
        return (info.st_size, Date(timeIntervalSince1970: Double(saved.tv_sec) + Double(saved.tv_nsec) / 1e9))
    }
}

/// Names an image that a script has made, also after its job has ended. The newest one is the image of the job.
///
/// The client sends a small copy along, because the service may not be allowed to open the folder of the file.
public struct ImageAsk: Ask {
    public static let name = "image"
    public typealias Answer = JobReport

    /// The longer side of the copy, in pixels.
    public static let longestSide = 1600
    /// The size of the copy. In a message it takes a third more, and that has to stay below `Wire.longestLine`.
    public static let mostBytes = 2 << 20

    public var job: JobID
    /// Its absolute path.
    public var file: String
    public var width: Int
    public var height: Int
    public var bytes: Int64
    public var modifiedAt: Date
    public var at: Date
    /// The small copy, as the contents of a JPEG or PNG file.
    public var copyData: Data
    public var sender: Sender

    public init(
        job: JobID, file: String, width: Int, height: Int, bytes: Int64, modifiedAt: Date, at: Date,
        copyData: Data, sender: Sender
    ) {
        self.job = job
        self.file = file
        self.width = width
        self.height = height
        self.bytes = bytes
        self.modifiedAt = modifiedAt
        self.at = at
        self.copyData = copyData
        self.sender = sender
    }
}

/// The jobs that are tests of the same thing: with the same name from the same sender, or for the owner of the Mac from the
/// same folder. Only those with something to see, which is an image or the one frame that they rendered.
public struct SeriesAsk: Ask {
    public static let name = "series"
    public var job: JobID
    public init(job: JobID) { self.job = job }

    public struct Answer: Codable, Hashable, Sendable {
        /// Newest first, up to 200.
        public var jobs: [JobReport]
        public init(jobs: [JobReport]) { self.jobs = jobs }
    }
}
