import Foundation

/// Why a job isn't rendering. Every waiting job has exactly one, the first thing that has to change.
public enum WaitReason: Hashable, Sendable {
    case onHold
    case mac(MacHold)
    case setHours
    case jobs([JobID])
    case disk(free: Int64, lowest: Int64)
    /// It can't run on this Mac with the current limits.
    case tooBig(needs: Int64, most: Int64)
    case turn(after: JobID)
    case outsideRender
    case memory(needs: Int64, available: Int64)
    /// Less is free than the owner wants to keep, before this job takes any.
    case lowMemory(free: Int64, keep: Int64)
    /// Runs alone the first time, so its memory can be measured.
    case mustRunAlone(running: JobID)
    case beingMeasured(JobID)
    /// Holding back so the job at the front gets the room it needs.
    case roomKeptFor(JobID)
    case nextBreak(of: JobID)
    case closing(JobID)
    /// This job is on a break for another one.
    case onBreak(for: JobID)
}

extension WaitReason {
    /// One plain sentence. `name` turns a job number into what the reader calls it.
    public func sentence(name: (JobID) -> String = { "job \($0)" }) -> String {
        switch self {
        case .onHold: "On hold until you start it"
        case .mac(.battery(let percent)): "Waiting for power. The battery is at \(percent)%"
        case .mac(.someoneIsUsingIt): "Waiting until the Mac is idle"
        case .mac(.recoveringFromGPUReset): "Waiting after a GPU reset"
        case .mac(.queuePaused): "The queue is paused"
        case .setHours: "Waiting for its set hours"
        case .jobs(let ids):
            "Waiting for \(ids.map(name).formatted(.list(type: .and).locale(Self.english)))"
        case .disk(let free, let lowest):
            "Waiting for disk space. \(Self.disk(free)) is free, \(Self.disk(lowest)) is kept free"
        case .tooBig(let needs, let most):
            "Needs \(Self.memory(needs)) of memory. The current limit allows \(Self.memory(most))"
        case .turn(let id): "Queued behind \(name(id))"
        case .outsideRender: "Waiting for a render started outside Bullpen"
        case .memory(let needs, let available):
            "Waiting for memory. Needs \(Self.memory(needs)), \(Self.memory(max(0, available))) is available"
        case .lowMemory(let free, let keep):
            "Waiting for memory. \(Self.memory(max(0, free))) is free, \(Self.memory(keep)) is kept free"
        case .mustRunAlone(let id): "Runs alone the first time. Waiting for \(name(id))"
        case .beingMeasured(let id): "Waiting while the memory use of \(name(id)) is measured"
        case .roomKeptFor(let id): "Waiting so \(name(id)) can start first"
        case .nextBreak(let id): "Runs after the current frame of \(name(id))"
        case .closing(let id): "Waiting for \(name(id)) to close and free its memory"
        case .onBreak(let id): "Paused for \(name(id))"
        }
    }

    private static let english = Locale(identifier: "en_US")

    private static func memory(_ bytes: Int64) -> String { amount(Double(bytes) / Double(1 << 30)) }
    private static func disk(_ bytes: Int64) -> String { amount(Double(bytes) / 1e9) }
    private static func amount(_ gigabytes: Double) -> String {
        let digits = gigabytes < 10 ? 0...1 : 0...0
        return gigabytes.formatted(.number.precision(.fractionLength(digits)).locale(english)) + " GB"
    }
}
