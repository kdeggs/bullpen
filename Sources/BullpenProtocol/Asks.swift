import BullpenCore
import Foundation

/// The whole queue: what is running, next, waiting and lately finished.
public struct StatusAsk: Ask {
    public static let name = "status"
    public init() {}

    public struct Answer: Codable, Hashable, Sendable {
        public var rendering: [JobReport]
        /// Next one first.
        public var line: [JobReport]
        public var ended: [JobReport]

        public init(rendering: [JobReport], line: [JobReport], ended: [JobReport]) {
            self.rendering = rendering
            self.line = line
            self.ended = ended
        }
    }
}

public struct ShowAsk: Ask {
    public static let name = "show"
    public typealias Answer = JobReport
    public var job: JobID
    public init(job: JobID) { self.job = job }
}

/// Who submits a job. The same agent in the same project counts as the same one.
///
/// This prevents mistakes between agents of one person. It isn't a security barrier.
public struct Sender: Codable, Hashable, Sendable {
    public var name: String
    public var project: String?
    /// The agent's session, if it has one.
    public var session: String?

    public init(name: String, project: String? = nil, session: String? = nil) {
        self.name = name
        self.project = project
        self.session = session
    }

    /// Without a project only the same session counts, or any two scripts would own each other's jobs. So the
    /// command always sends a project, and for a person in Terminal that is the folder they are in.
    public func owns(_ other: Sender) -> Bool {
        guard name == other.name, project == other.project else { return false }
        return project != nil || (session != nil && session == other.session)
    }
}

public struct AddAsk: Ask {
    public static let name = "add"
    public typealias Answer = JobReport

    public var command: [String]
    public var directory: String
    /// Only `PATH` and the variables the sender named. Never the whole environment.
    public var environment: [String: String]
    public var sender: Sender
    public var name: String?
    public var folder: String?
    public var frames: FrameSet?
    public var frameCommand: [String]?
    public var testFrames: FrameSet?
    public var firstFrames: FrameSet?
    public var workload: Workload?
    public var memoryBytes: Int64?
    public var expectedSeconds: Double?
    public var waitsFor: [JobID]?
    /// Whether the job may pause between frames so another job can run.
    public var allowPauses: Bool?
    public var note: String?

    public init(command: [String], directory: String, environment: [String: String], sender: Sender) {
        self.command = command
        self.directory = directory
        self.environment = environment
        self.sender = sender
    }
}

public struct ControlAsk: Ask {
    public static let name = "control"
    public typealias Answer = JobReport

    public enum Action: String, Codable, Sendable, CaseIterable {
        case pause, resume, cancel, approve
        case stopAfterFrame = "stop_after_frame"
    }

    public var job: JobID
    public var action: Action
    public var sender: Sender

    public init(job: JobID, action: Action, sender: Sender) {
        self.job = job
        self.action = action
        self.sender = sender
    }
}
