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

    public init(leastSeconds: Double, mostSeconds: Double, basedOn: Basis) {
        self.leastSeconds = leastSeconds
        self.mostSeconds = mostSeconds
        self.basedOn = basedOn
    }
}
