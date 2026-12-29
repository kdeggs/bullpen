import BullpenCore
import Foundation

/// A job as every client sees it. This is what `bullpen status <job> --json` prints.
///
/// A value that isn't known is left out. It is never zero or a guess.
public struct JobReport: Codable, Hashable, Sendable {
    /// New states may appear within version 1. Go by `hasEnded` of the report for one you don't know.
    public struct State: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let held = State(rawValue: "held")
        public static let waiting = State(rawValue: "waiting")
        public static let rendering = State(rawValue: "rendering")
        /// Stands still between frames so another job can run.
        public static let pausedForJob = State(rawValue: "paused_for_job")
        public static let paused = State(rawValue: "paused")
        public static let needsApproval = State(rawValue: "needs_approval")
        public static let finished = State(rawValue: "finished")
        public static let failed = State(rawValue: "failed")
        public static let cancelled = State(rawValue: "cancelled")
    }

    public var job: JobID
    public var name: String
    public var state: State
    /// Why it isn't rendering, or why it failed, as one plain sentence.
    public var reason: String?
    public var framesDone: Int?
    public var framesTotal: Int?
    public var timeLeft: TimeLeft?
    public var submittedBy: String
    public var addedAt: Date
    public var startedAt: Date?
    public var endedAt: Date?
    public var command: [String]
    public var folder: String?
    public var log: String?
    public var note: String?
    /// Where it stands in line, unless Bullpen decides.
    public var placement: Placement?
    /// It goes on only when somebody does something: approves it, or resumes it. Anything else it waits for, such as
    /// power, a drive or its hours, ends by itself.
    public var needsAnswer: Bool?
    /// The jobs that have to end or take a break before this one can start. Only in the answer to `show`.
    public var behind: [JobID]?
    /// Only in the answer to `show`.
    public var details: Details?

    /// The service gives every ended job an end time, and takes it away if the job goes back in line. That way a
    /// client can also tell for a state added later.
    public var hasEnded: Bool {
        switch state {
        case .finished, .failed, .cancelled: true
        case .held, .waiting, .rendering, .pausedForJob, .paused, .needsApproval: false
        default: endedAt != nil
        }
    }

    public init(
        job: JobID, name: String, state: State, reason: String? = nil, framesDone: Int? = nil,
        framesTotal: Int? = nil, timeLeft: TimeLeft? = nil, submittedBy: String, addedAt: Date,
        startedAt: Date? = nil,
        endedAt: Date? = nil, command: [String], folder: String? = nil, log: String? = nil,
        note: String? = nil
    ) {
        self.job = job
        self.name = name
        self.state = state
        self.reason = reason
        self.framesDone = framesDone
        self.framesTotal = framesTotal
        self.timeLeft = timeLeft
        self.submittedBy = submittedBy
        self.addedAt = addedAt
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.command = command
        self.folder = folder
        self.log = log
        self.note = note
    }
}

extension JobReport {
    /// What a new session needs to pick up a job.
    public struct Details: Codable, Hashable, Sendable {
        public struct Scene: Codable, Hashable, Sendable {
            public var program: String?
            public var engine: String?
            public var width: Int?
            public var height: Int?
            public var samples: Int?
            public var format: String?
            /// Since the program loaded it. The render goes on with the version it loaded.
            public var changedAt: Date?
            /// Finished frames from an older version of the scene.
            public var olderFrames: FrameSet?
            /// Linked files that couldn't be read, so a change in them goes unnoticed.
            public var uncheckedFiles: Int?
            public init() {}
        }
        public struct Current: Codable, Hashable, Sendable {
            public var frame: Int
            public var began: Date
            public var sample: Int?
            public var samples: Int?
            public init(frame: Int, began: Date, sample: Int? = nil, samples: Int? = nil) {
                self.frame = frame
                self.began = began
                self.sample = sample
                self.samples = samples
            }
        }
        public struct FrameTime: Codable, Hashable, Sendable {
            public var frame: Int
            public var seconds: Double
            public init(frame: Int, seconds: Double) {
                self.frame = frame
                self.seconds = seconds
            }
        }

        public var current: Current?
        public var scene: Scene?
        public var frames: FrameSet?
        public var framesFailed: FrameSet?
        /// Finished frames in a format that Bullpen can't check.
        public var framesUnchecked: FrameSet?
        /// Frames that were rendering when the GPU was reset. They may be damaged.
        public var framesDuringReset: FrameSet?
        public var testFrames: FrameSet?
        /// In the order they were finished, the last 200 at most.
        public var frameTimes: [FrameTime]?
        public var memoryBytes: Int64?
        public var waitsFor: [JobID]?
        public var warnings: [String]?
        /// The job this one pauses for after the current frame.
        public var pausesFor: JobID?
        /// Which place in line it has, starting at 1.
        public var line: Int?
        public init() {}
    }
}

/// A forecast, always a range, always with what it is based on.
public struct TimeLeft: Codable, Hashable, Sendable {
    /// New ones may appear within version 1.
    public struct Basis: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let recentFrames = Basis(rawValue: "recent_frames")
        public static let pastRender = Basis(rawValue: "past_render")
        public static let submitter = Basis(rawValue: "submitter")
    }

    public var leastSeconds: Double
    public var mostSeconds: Double
    public var basedOn: Basis
    /// When the job should be done, with everything that comes before it. Missing while nobody can say, such as for a
    /// paused job.
    public var earliestFinish: Date?
    public var latestFinish: Date?
    /// Why it takes longer than before, in one sentence, if a reading of the Mac shows a likely reason.
    public var slowdown: String?

    public init(leastSeconds: Double, mostSeconds: Double, basedOn: Basis) {
        self.leastSeconds = leastSeconds
        self.mostSeconds = mostSeconds
        self.basedOn = basedOn
    }
}
