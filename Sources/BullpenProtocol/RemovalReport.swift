import BullpenCore

/// What `bullpen uninstall` wants from `bullpend --remove-data`, which works without a running service.
public struct RemovalAsk: Codable, Hashable, Sendable {
    public var sender: Sender
    /// Whether jobs that haven't ended may go too.
    public var givesUpJobs: Bool
    /// Only says what is there, also while a service runs.
    public var onlyLooks: Bool

    public init(sender: Sender, givesUpJobs: Bool = false, onlyLooks: Bool = false) {
        self.sender = sender
        self.givesUpJobs = givesUpJobs
        self.onlyLooks = onlyLooks
    }
}

public struct RemovalReport: Codable, Hashable, Sendable {
    public struct Script: Codable, Hashable, Sendable {
        public var job: JobID
        public var name: String
        public init(job: JobID, name: String) {
            self.job = job
            self.name = name
        }
    }

    /// Why nothing was removed, if that is so.
    public var problem: Problem?
    /// Scripts that somebody runs with `bullpen turn` and that are still running.
    public var scripts: [Script] = []
    /// Output folders whose hidden folder still has files: replaced frames, frames that never got into place, or files
    /// of another Bullpen.
    public var foldersWithFrames: [String] = []
    /// Output folders that aren't there or can't be opened, so a hidden folder may be left in them.
    public var foldersNotReached: [String] = []
    /// Whether the queue couldn't be read, so nobody knows which folders it used.
    public var isQueueUnreadable = false
    /// Whether the folder of the queue is still there, because it has files from somebody else.
    public var hasOtherFiles = false

    public init() {}
}
