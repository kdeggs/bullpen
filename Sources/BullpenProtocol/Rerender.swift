import BullpenCore

/// Renders chosen frames of a job again. Every other frame stays, and so does each of these until its new version is
/// whole. The one before is kept apart.
public struct RerenderAsk: Ask {
    public static let name = "rerender"
    public typealias Answer = JobReport

    public var job: JobID?
    /// Instead of the job: the output folder, whole. The newest job that has all of these frames there
    /// counts.
    public var folder: String?
    /// Missing means the marked ones.
    public var frames: FrameSet?
    public var sender: Sender
    /// For the owner, if they have to decide.
    public var why: String?

    public init(job: JobID?, folder: String? = nil, frames: FrameSet?, sender: Sender, why: String? = nil) {
        self.job = job
        self.folder = folder
        self.frames = frames
        self.sender = sender
        self.why = why
    }
}

/// Marks frames to render again later, or takes the marks away.
public struct MarkAsk: Ask {
    public static let name = "mark"
    public var job: JobID?
    /// Instead of the job, as in `rerender`.
    public var folder: String?
    /// Missing means all marked ones, which only makes sense to take marks away or to ask for them.
    public var frames: FrameSet?
    /// Missing changes nothing.
    public var isMarked: Bool?
    public var sender: Sender

    public init(
        job: JobID?, folder: String? = nil, frames: FrameSet? = nil, isMarked: Bool? = nil, sender: Sender
    ) {
        self.job = job
        self.folder = folder
        self.frames = frames
        self.isMarked = isMarked
        self.sender = sender
    }

    public struct Answer: Codable, Hashable, Sendable {
        public var job: JobID
        public var name: String
        /// All that are marked now.
        public var marked: FrameSet
        public init(job: JobID, name: String, marked: FrameSet) {
            self.job = job
            self.name = name
            self.marked = marked
        }
    }
}
