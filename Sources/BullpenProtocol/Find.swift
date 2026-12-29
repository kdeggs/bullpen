import BullpenCore
import Foundation

/// Finds jobs by name, sender, output folder or number, and finished frames by number, also in jobs that ended long ago.
///
/// `opening 88` is frame 88 of every job with "opening" in it, and `88` alone that frame of the newest jobs.
public struct FindAsk: Ask {
    public static let name = "find"
    public var text: String
    public init(text: String) { self.text = text }

    public struct Frame: Codable, Hashable, Sendable {
        public var job: JobID
        /// Of the job.
        public var name: String
        public var frame: JobReport.LatestFrame
        public init(job: JobID, name: String, frame: JobReport.LatestFrame) {
            self.job = job
            self.name = name
            self.frame = frame
        }
    }
    public struct Answer: Codable, Hashable, Sendable {
        /// Newest first.
        public var jobs: [JobReport]
        public var frames: [Frame]
        /// There are more than these.
        public var isCut: Bool?
        public init(jobs: [JobReport], frames: [Frame], isCut: Bool? = nil) {
            self.jobs = jobs
            self.frames = frames
            self.isCut = isCut
        }
    }
}
