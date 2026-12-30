import BullpenCore
import Foundation

/// Every job that has ended, newest first, or those that fit.
public struct HistoryAsk: Ask {
    public static let name = "history"
    /// `finished`, `failed` or `cancelled`.
    public var state: JobReport.State?
    public var submittedBy: String?
    /// Words that the name, sender, folder or command has to have, or the number of a job.
    public var text: String?
    /// Up to 1,000. Without it, 100.
    public var limit: Int?
    /// The `version` of an answer to the same question. If nothing has changed since, there are no `jobs` in the new one.
    public var since: String?
    public init(
        state: JobReport.State? = nil, submittedBy: String? = nil, text: String? = nil, limit: Int? = nil,
        since: String? = nil
    ) {
        self.state = state
        self.submittedBy = submittedBy
        self.text = text
        self.limit = limit
        self.since = since
    }

    public struct Answer: Codable, Hashable, Sendable {
        public var version: String
        /// Newest first. Missing if nothing has changed since the version in the question.
        public var jobs: [JobReport]?
        /// How many fit, also if there are more than in `jobs`.
        public var count: Int
        /// Everybody who has a job in the history, whatever was asked for, the busiest first.
        public var submitters: [String]
        public init(version: String, jobs: [JobReport]?, count: Int, submitters: [String]) {
            self.version = version
            self.jobs = jobs
            self.count = count
            self.submitters = submitters
        }
    }
}

/// Takes jobs that have ended off the lists of jobs: the queue, the history and the search. Their frames stay, and Bullpen
/// still knows whose they are. Only the owner can do that.
public struct RemoveAsk: Ask {
    public static let name = "remove"
    /// One job.
    public var job: JobID?
    /// Or all that ended before this.
    public var before: Date?
    /// Changes nothing, and says how many it would be.
    public var onlyCounts: Bool?
    public var sender: Sender
    public init(job: JobID? = nil, before: Date? = nil, onlyCounts: Bool? = nil, sender: Sender) {
        self.job = job
        self.before = before
        self.onlyCounts = onlyCounts
        self.sender = sender
    }

    public struct Answer: Codable, Hashable, Sendable {
        /// How many were removed, or would be.
        public var jobs: Int
        public init(jobs: Int) { self.jobs = jobs }
    }
}
