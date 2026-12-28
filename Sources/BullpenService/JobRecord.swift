import BullpenCore
import BullpenProtocol
import Foundation

/// Everything the service remembers about a job.
public struct JobRecord: Hashable, Sendable, Identifiable {
    /// What was asked for. It changes only when someone changes the job.
    public struct Request: Hashable, Sendable, Codable {
        public var name: String
        public var command: [String]
        public var directory: String
        /// `PATH` and the variables the sender named. Never the whole environment.
        public var environment: [String: String]
        public var sender: Sender
        /// Where the frames go, if the sender said so.
        public var folder: String?
        public var frames: FrameSet?
        public var frameCommand: [String]?
        public var testFrames: FrameSet?
        public var firstFrames: FrameSet?
        public var workload: Workload
        public var memoryBytes: Int64?
        public var expectedSeconds: Double?
        public var waitsFor: [JobID]
        public var allowPauses: Bool
        public var note: String?
    }

    /// What a restart must not forget. Whether a program is open right now isn't part of it.
    public enum State: String, Hashable, Sendable, Codable {
        case waiting, rendering, paused
        case needsApproval = "needs_approval"
        case finished, failed, cancelled

        public var hasEnded: Bool { self == .finished || self == .failed || self == .cancelled }
    }

    public let id: JobID
    public var request: Request
    public var state: State
    public var placement: Placement
    public var placedAt: Date
    public var addedAt: Date
    public var startedAt: Date?
    public var endedAt: Date?
    public var reason: String?
    /// Whether the test frames were approved.
    public var isApproved: Bool

    /// The state as it looks after the service or the Mac restarted. Nothing renders any more.
    public var afterRestart: JobRecord {
        var record = self
        if record.state == .rendering { record.state = .waiting }
        return record
    }
}

/// One frame of a job, once something has happened to it.
public struct FrameRecord: Hashable, Sendable {
    public enum State: String, Hashable, Sendable, Codable {
        /// Read back in full and moved into place.
        case done
        /// Every retry failed.
        case failed
    }

    public var job: JobID
    public var frame: Int
    public var state: State
    public var files: [String]
    public var seconds: Double?
    public var attempts: Int
    /// Which version of the scene rendered it.
    public var scene: String?
    public var at: Date
}
