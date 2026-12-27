import BullpenCore
import Foundation

/// A job as every client sees it. This is what `bullpen status <job> --json` prints.
///
/// A value that isn't known is left out. It is never zero or a guess.
public struct JobReport: Codable, Hashable, Sendable {
    public enum State: String, Codable, Sendable, CaseIterable {
        case held, waiting, rendering
        case onBreak = "on_break"
        case paused
        case needsApproval = "needs_approval"
        case finished, failed, cancelled

        public var hasEnded: Bool { self == .finished || self == .failed || self == .cancelled }
    }

    public var job: JobID
    public var name: String
    public var state: State
    /// Why it isn't rendering, or why it failed, as one plain sentence.
    public var reason: String?
    public var framesDone: Int?
    public var framesTotal: Int?
    public var timeLeft: TimeLeft?
    public var sentBy: String
    public var addedAt: Date
    public var startedAt: Date?
    public var endedAt: Date?
    public var command: [String]
    public var folder: String?
    public var log: String?
    public var note: String?

    public init(
        job: JobID, name: String, state: State, reason: String? = nil, framesDone: Int? = nil,
        framesTotal: Int? = nil, timeLeft: TimeLeft? = nil, sentBy: String, addedAt: Date,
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
        self.sentBy = sentBy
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
    public enum Basis: String, Codable, Sendable {
        case recentFrames = "recent_frames"
        case pastRender = "past_render"
        case sender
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
