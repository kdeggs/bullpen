import BullpenCore

/// What `bullpen uninstall` wants from `bullpend --remove-data`, which works without a running service.
public struct RemovalAsk: Codable, Hashable, Sendable {
    public var sender: Sender
    /// Whether jobs that haven't ended may go too.
    public var givesUpJobs: Bool
    /// Whether there has to be a queue, because its service is installed.
    public var expectsQueue: Bool
    /// Only says what is there, also while a service runs.
    public var onlyLooks: Bool
    /// Whether a service was there, so the folder is Bullpen's own even without a queue.
    public var hadService: Bool?

    public init(
        sender: Sender, givesUpJobs: Bool = false, expectsQueue: Bool = false, onlyLooks: Bool = false
    ) {
        self.sender = sender
        self.givesUpJobs = givesUpJobs
        self.expectsQueue = expectsQueue
        self.onlyLooks = onlyLooks
    }
}

public struct RemovalReport: Codable, Hashable, Sendable {
    public struct Script: Codable, Hashable, Sendable {
        public var job: JobID
        public var name: String
        public var isRunning: Bool
        public init(job: JobID, name: String, isRunning: Bool) {
            self.job = job
            self.name = name
            self.isRunning = isRunning
        }
    }

    /// Why nothing was removed, if that is so.
    public var problem: Problem?
    public var hasQueue = false
    /// Scripts that somebody runs with `bullpen turn`, still waiting or still running.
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
