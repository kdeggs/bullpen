import BullpenCore
import Foundation

/// Something that only the owner of the Mac may decide, asked for by somebody else: a change to a job that isn't theirs, or
/// going ahead of one.
public struct ChangeRequest: Codable, Hashable, Sendable, Identifiable {
    /// New kinds may appear within version 1. A client that doesn't know one can still show it and decline it.
    public struct Kind: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        /// Another place in line. `placement` says which.
        public static let move = Kind(rawValue: "move")
        public init(_ action: ControlAsk.Action) { rawValue = action.rawValue }
        public var action: ControlAsk.Action? { .init(rawValue: rawValue) }
    }
    public struct State: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }

        public static let open = State(rawValue: "open")
        public static let allowed = State(rawValue: "allowed")
        public static let declined = State(rawValue: "declined")
        /// Nobody has to decide any more, because the job has ended.
        public static let expired = State(rawValue: "expired")
    }

    /// What would happen if the owner allowed a move, worked out by the scheduler. Every time is an estimate.
    public struct Effect: Codable, Hashable, Sendable {
        /// When a job should be done. Missing if nobody can say it.
        public struct Finish: Codable, Hashable, Sendable {
            public var earliest: Date
            public var latest: Date
            public init(earliest: Date, latest: Date) {
                self.earliest = earliest
                self.latest = latest
            }
        }
        public struct Change: Codable, Hashable, Sendable {
            public var job: JobID
            public var name: String
            public var finishNow: Finish?
            public var finishThen: Finish?
            public init(job: JobID, name: String, finishNow: Finish?, finishThen: Finish?) {
                self.job = job
                self.name = name
                self.finishNow = finishNow
                self.finishThen = finishThen
            }
        }
        /// The render that would pause after its frame.
        public var pauses: JobID?
        /// The job itself first, and then each one that would be done at another time.
        public var changes: [Change]
        public init(pauses: JobID? = nil, changes: [Change]) {
            self.pauses = pauses
            self.changes = changes
        }
    }

    public var id: Int
    public var state: State
    public var kind: Kind
    public var job: JobID
    /// Of the job.
    public var name: String
    public var placement: Placement?
    /// The job it would go ahead of.
    public var ahead: JobID?
    public var aheadName: String?
    public var requestedBy: String
    /// In the words of whoever asks.
    public var why: String?
    public var at: Date
    public var answeredAt: Date?
    /// Only for an open move, and only in the answer to `requests`.
    public var effect: Effect?

    public init(
        id: Int, state: State, kind: Kind, job: JobID, name: String, placement: Placement? = nil,
        ahead: JobID? = nil, aheadName: String? = nil, requestedBy: String, why: String? = nil, at: Date,
        answeredAt: Date? = nil
    ) {
        self.id = id
        self.state = state
        self.kind = kind
        self.job = job
        self.name = name
        self.placement = placement
        self.ahead = ahead
        self.aheadName = aheadName
        self.requestedBy = requestedBy
        self.why = why
        self.at = at
        self.answeredAt = answeredAt
    }
}

/// The open requests, and the ones that were answered lately.
public struct RequestsAsk: Ask {
    public static let name = "requests"
    public init() {}

    public struct Answer: Codable, Hashable, Sendable {
        /// Oldest first.
        public var open: [ChangeRequest]
        /// Newest first.
        public var answered: [ChangeRequest]
        public init(open: [ChangeRequest], answered: [ChangeRequest]) {
            self.open = open
            self.answered = answered
        }
    }
}

/// Only the owner of the Mac may answer. If the change isn't possible right now, the request stays open.
public struct AnswerRequestAsk: Ask {
    public static let name = "answer_request"
    public typealias Answer = ChangeRequest

    public var request: Int
    public var allows: Bool
    public var sender: Sender

    public init(request: Int, allows: Bool, sender: Sender) {
        self.request = request
        self.allows = allows
        self.sender = sender
    }
}

extension Reading {
    /// What a request asks for, as a question to the owner.
    public static func question(_ request: ChangeRequest) -> String {
        switch request.kind.action {
        case .pause: return "Pause \(request.name)?"
        case .resume: return "Resume \(request.name)?"
        case .resumeReplacing: return "Resume \(request.name) and replace the files in its way?"
        case .cancel: return "Cancel \(request.name)?"
        case .stopAfterFrame: return "Stop \(request.name) after this frame?"
        case .approve: return "Approve the test frames of \(request.name)?"
        case nil: break
        }
        guard request.kind == .move else { return "Change \(request.name)?" }
        if let other = request.aheadName { return "Move \(request.name) ahead of \(other)?" }
        return "Move \(request.name)?"
    }
}
