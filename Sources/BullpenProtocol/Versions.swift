import BullpenCore
import Foundation

/// Other versions of one frame, to compare it with: ones that newer versions have replaced, and the same frame from other
/// jobs of the same scene. The newest first.
public struct VersionsAsk: Ask {
    public static let name = "versions"
    public var job: JobID
    public var frame: Int
    public init(job: JobID, frame: Int) {
        self.job = job
        self.frame = frame
    }

    public struct Version: Codable, Hashable, Sendable, Identifiable {
        public var file: String
        /// When it was replaced, or finished.
        public var at: Date
        /// The other job that rendered it. Missing for one that was replaced here.
        public var job: JobID?
        /// As in the report of a job.
        public var look: String?
        /// What that job is called.
        public var name: String?
        public var id: String { file }
        public init(file: String, at: Date, job: JobID? = nil, look: String? = nil, name: String? = nil) {
            self.look = look
            self.file = file
            self.at = at
            self.job = job
            self.name = name
        }
    }
    public struct Answer: Codable, Hashable, Sendable {
        public var versions: [Version]
        public init(versions: [Version]) { self.versions = versions }
    }
}
