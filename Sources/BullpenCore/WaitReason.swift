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
        case .mac(.updating): "Waiting while Bullpen updates"
        case .mac(.queuePaused): "The queue is paused"
        case .setHours: "Waiting for the hours set for long renders"
        case .jobs(let ids):
            "Waiting for \(ids.map(name).formatted(.list(type: .and).locale(Self.english)))"
        case .disk(let free, let lowest):
            "Waiting for disk space. \(Self.disk(free, not: lowest)) is free, at least \(Self.disk(lowest)) must stay free"
        case .tooBig(let needs, let most):
            "Can't start. Needs \(Self.memory(needs, not: most)) of memory. The current limit is \(Self.memory(most))"
        case .turn(let id): "Queued behind \(name(id))"
        case .outsideRender: "Waiting for a render started outside Bullpen"
        case .memory(let needs, let available):
            "Waiting for \(Self.memory(needs)) of memory, \(Self.memory(max(0, available), not: needs)) is available"
        case .lowMemory(let free, let keep):
            "Waiting for memory. \(Self.memory(max(0, free), not: keep)) is free, at least \(Self.memory(keep)) must stay free"
        case .mustRunAlone(let id): "Runs alone the first time. Waiting for \(name(id))"
        case .beingMeasured(let id): "Waiting for the memory use of \(name(id)) to be measured"
        case .roomKeptFor(let id): "Waiting to leave room for \(name(id))"
        case .nextBreak(let id): "Runs after the current frame of \(name(id))"
        case .closing(let id): "Waiting for the program of \(name(id)) to close and free its memory"
        case .onBreak(let id): "Paused for \(name(id))"
        }
    }

    private static let english = Locale(identifier: "en_US")

    private static func memory(_ bytes: Int64, not other: Int64? = nil) -> String {
        amount(bytes, unit: 1 << 30, not: other)
    }
    private static func disk(_ bytes: Int64, not other: Int64? = nil) -> String {
        amount(bytes, unit: 1_000_000_000, not: other)
    }

    /// Rounds the way a person would. If that makes it look the same as `other`, it shows more digits.
    private static func amount(_ bytes: Int64, unit: Int64, not other: Int64?) -> String {
        func text(_ bytes: Int64, digits: Int) -> String {
            let gigabytes = Double(bytes) / Double(unit)
            let shown = max(digits, gigabytes < 10 ? 1 : 0)
            return gigabytes.formatted(.number.precision(.fractionLength(0...shown)).locale(english)) + " GB"
        }
        let short = text(bytes, digits: 0)
        guard let other, other != bytes, short == text(other, digits: 0) else { return short }
        return text(bytes, digits: 2)
    }
}
