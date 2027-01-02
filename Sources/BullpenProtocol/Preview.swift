import BullpenCore
import Foundation

/// Where a job would stand if it were added right now. It is checked the same way, and nothing is saved.
public struct PreviewAsk: Ask {
    public static let name = "preview"
    public var job: AddAsk
    public init(job: AddAsk) { self.job = job }

    public struct Answer: Codable, Hashable, Sendable {
        /// What the job would be called.
        public var name: String
        /// The whole queue with this job in it, what renders now first. The place without a number is the new job's.
        /// Missing if the Mac can't be read.
        public var line: [JobID?]?
        public var startsNow: Bool?
        /// The render that would pause for it after its frame.
        public var pauses: JobID?
        /// Why it would wait.
        public var reason: String?
        /// When it should be done. Missing if nobody can say it.
        public var finish: ChangeRequest.Effect.Finish?
        /// Where its frames go. Missing if only the scene knows.
        public var folder: String?
        /// On the drive of its output folder.
        public var freeDiskBytes: Int64?
        /// What its frames should take, going by a past render of the same scene. An estimate.
        public var sizeBytes: Int64?
        public var bytesPerFrame: Int64?
        /// If the folder has pictures already with frame numbers of this job.
        public var framesThere: String?
        /// Why the command for the end of the job couldn't run as things are now, if so. It doesn't keep the job from
        /// being added, because the render may still make the program.
        public var afterwardsProblem: String?
        /// What to know if a job that hasn't ended saves the same frames into the same folder.
        public var folderProblem: String?
        public init(name: String, freeDiskBytes: Int64? = nil) {
            self.name = name
            self.freeDiskBytes = freeDiskBytes
        }
    }
}
