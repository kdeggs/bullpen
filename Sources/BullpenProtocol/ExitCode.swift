/// What a finished `bullpen` command tells a script.
public enum ExitCode: Int32, Sendable, CaseIterable {
    case done = 0
    case failed = 1
    case usage = 2
    case serviceUnreachable = 3
    case needsApproval = 4
    case stillRunning = 5
    /// Also from `bullpen turn`, if the job was cancelled before the script could start.
    case cancelled = 6
    /// It goes on only when somebody does something, such as resuming it.
    case needsSomeone = 7
    /// Only from `bullpen turn`, if Bullpen itself is the problem. A caller may go on without Bullpen then, so a
    /// cancelled job never ends with this. Otherwise `turn` returns whatever the caller's own command returned.
    case turnFailed = 125

    /// How `bullpen wait` ends for a job like this, or `nil` if it should keep waiting.
    public init?(for job: JobReport) {
        switch job.state {
        case .finished: self = .done
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        case .needsApproval: self = .needsApproval
        case .held, .paused, .waiting:
            guard job.needsAnswer == true else { return nil }
            self = .needsSomeone
        case .rendering, .pausedForJob: return nil
        default:
            // A state from a newer service. If the job has ended, don't call it a success without knowing.
            guard job.hasEnded else { return nil }
            self = .failed
        }
    }
}
