import BullpenCore
import Foundation

/// How much room the frames of each job take, the largest first.
public struct SpaceAsk: Ask {
    public static let name = "space"
    public init() {}

    public struct Entry: Codable, Hashable, Sendable {
        public var job: JobID
        public var name: String
        public var folder: String
        public var frames: Int
        public var bytes: Int64
        /// Versions that newer ones have replaced, in the hidden folder beside the frames.
        public var replacedBytes: Int64?
        /// Missing while the job goes on.
        public var endedAt: Date?
        public init(
            job: JobID, name: String, folder: String, frames: Int, bytes: Int64, replacedBytes: Int64? = nil,
            endedAt: Date? = nil
        ) {
            self.job = job
            self.name = name
            self.folder = folder
            self.frames = frames
            self.bytes = bytes
            self.replacedBytes = replacedBytes
            self.endedAt = endedAt
        }
    }
    public struct Answer: Codable, Hashable, Sendable {
        public var jobs: [Entry]
        /// On the drive of the render that runs or ran last.
        public var freeBytes: Int64?
        public var totalBytes: Int64?
        /// How many more frames like the last ones fit, beside the space that has to stay free.
        public var framesThatFit: Int?
        public init(
            jobs: [Entry], freeBytes: Int64? = nil, totalBytes: Int64? = nil, framesThatFit: Int? = nil
        ) {
            self.jobs = jobs
            self.freeBytes = freeBytes
            self.totalBytes = totalBytes
            self.framesThatFit = framesThatFit
        }
    }
}

/// Moves the frames of a job that has ended to the Trash, or only the versions that were replaced.
///
/// A frame that somebody has changed since stays. The job stays in the history.
public struct TrashAsk: Ask {
    public static let name = "trash"
    public var job: JobID
    public var onlyReplaced: Bool?
    public var sender: Sender
    public init(job: JobID, onlyReplaced: Bool? = nil, sender: Sender) {
        self.job = job
        self.onlyReplaced = onlyReplaced
        self.sender = sender
    }

    public struct Answer: Codable, Hashable, Sendable {
        public var frames: Int
        public var bytes: Int64
        /// Frames that have changed since they were rendered, or that couldn't be moved.
        public var framesKept: Int
        /// Why something couldn't be moved.
        public var reason: String?
        public init(frames: Int, bytes: Int64, framesKept: Int, reason: String? = nil) {
            self.reason = reason
            self.frames = frames
            self.bytes = bytes
            self.framesKept = framesKept
        }
    }
}
