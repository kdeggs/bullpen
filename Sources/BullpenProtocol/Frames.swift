import BullpenCore
import Foundation

/// Every finished frame of a job, with what the automatic checks found.
public struct FramesAsk: Ask {
    public static let name = "frames"
    public var job: JobID
    /// The version of the last answer. If nothing has changed since, `frames` is missing in this one.
    public var since: String?
    public init(job: JobID, since: String? = nil) {
        self.job = job
        self.since = since
    }

    public struct Frame: Codable, Hashable, Sendable, Identifiable {
        public var frame: Int
        public var file: String?
        public var seconds: Double?
        public var at: Date
        public var bytes: Int64?
        /// More than one means that it was tried again.
        public var tries: Int
        /// To render again later.
        public var isMarked: Bool?
        /// Whether it replaced a version that was finished.
        public var isAgain: Bool?
        public var flags: [FrameFlag]?
        /// Checks that couldn't be made, such as for a jump without a frame on both sides.
        public var notChecked: [FrameFlag.Kind]?
        /// From 0 for black to 1 for white. Missing until somebody has looked at it.
        public var brightness: Double?
        /// How much it differs from the frame right before it, from 0 to 1.
        public var change: Double?
        /// As in the report of the job, if this one was rendered with another look.
        public var look: String?
        /// False if only the render program says that the file is whole.
        public var isChecked: Bool
        public var id: Int { frame }

        public init(
            frame: Int, file: String?, seconds: Double?, at: Date, bytes: Int64? = nil, tries: Int = 1,
            isMarked: Bool? = nil, isAgain: Bool? = nil, flags: [FrameFlag]? = nil,
            notChecked: [FrameFlag.Kind]? = nil, brightness: Double? = nil,
            change: Double? = nil, look: String? = nil,
            isChecked: Bool = true
        ) {
            self.look = look
            self.frame = frame
            self.file = file
            self.seconds = seconds
            self.at = at
            self.bytes = bytes
            self.tries = tries
            self.isMarked = isMarked
            self.isAgain = isAgain
            self.flags = flags
            self.notChecked = notChecked
            self.brightness = brightness
            self.change = change
            self.isChecked = isChecked
        }
    }
    public struct Answer: Codable, Hashable, Sendable {
        public var version: String
        /// In the order of their numbers.
        public var frames: [Frame]?
        /// Finished frames that nobody has looked at yet. The checks that need the picture come later for them.
        public var framesLeft: Int
        public init(version: String, frames: [Frame]?, framesLeft: Int) {
            self.version = version
            self.frames = frames
            self.framesLeft = framesLeft
        }
    }
}
