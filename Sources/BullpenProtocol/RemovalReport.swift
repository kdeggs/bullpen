/// What `bullpend --remove-data` did, for the command that asked for it.
public struct RemovalReport: Codable, Hashable, Sendable {
    /// Jobs that haven't ended. If there are any and nobody asked to give them up, nothing was removed.
    public var unfinished: Int
    /// Output folders where Bullpen keeps frames in its hidden folder: replaced ones, or ones that couldn't be moved.
    public var foldersWithFrames: [String]
    /// Output folders that couldn't be looked at, such as on a drive that isn't connected.
    public var foldersNotReached: [String]
    /// Whether the folder of the queue is still there, because it has files from somebody else.
    public var hasOtherFiles: Bool

    public init(
        unfinished: Int = 0, foldersWithFrames: [String] = [], foldersNotReached: [String] = [],
        hasOtherFiles: Bool = false
    ) {
        self.unfinished = unfinished
        self.foldersWithFrames = foldersWithFrames
        self.foldersNotReached = foldersNotReached
        self.hasOtherFiles = hasOtherFiles
    }
}
