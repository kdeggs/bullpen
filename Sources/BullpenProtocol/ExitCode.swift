/// What a finished `bullpen` command tells a script.
public enum ExitCode: Int32, Sendable, CaseIterable {
    case done = 0
    case failed = 1
    case usage = 2
    case serviceUnreachable = 3
    case needsApproval = 4
    case stillRunning = 5
    case cancelled = 6
    /// Only from `bullpen turn`, which otherwise returns whatever the caller's own command returned.
    case turnFailed = 125

    /// How `bullpen wait` ends for a job like this, or `nil` if it should keep waiting.
    public init?(for job: JobReport) {
        switch job.state {
        case .finished: self = .done
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        case .needsApproval: self = .needsApproval
        case .held, .waiting, .rendering, .pausedForJob, .paused: return nil
        default:
            // A state from a newer service. If the job has ended, don't call it a success without knowing.
            guard job.hasEnded else { return nil }
            self = .failed
        }
    }
}
