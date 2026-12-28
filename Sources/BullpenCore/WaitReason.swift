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
        case .onHold: "On hold until someone starts it"
        case .mac(.battery(let percent)): "Waits for power, the battery is at \(percent)%"
        case .mac(.someoneIsUsingIt): "Waits until nobody is using the Mac"
        case .mac(.restingAfterChipReset): "Rests after a graphics chip reset"
        case .mac(.queuePaused): "The queue is paused"
        case .setHours: "Waits for its set hours"
        case .jobs(let ids): "Waits for \(ids.map(name).formatted(.list(type: .and).locale(Self.english)))"
        case .disk(let free, let lowest):
            "Its disk has \(Self.disk(free)) free, and the lowest limit is \(Self.disk(lowest))"
        case .tooBig(let needs, let most):
            "Needs \(Self.memory(needs)) of memory. This Mac can give \(Self.memory(most)) with the current limit"
        case .turn(let id): "Waits its turn after \(name(id))"
        case .outsideRender: "Waits for a render started outside Bullpen"
        case .memory(let needs, let available):
            "Needs \(Self.memory(needs)) of memory, \(Self.memory(max(0, available))) is available"
        case .lowMemory(let free, let keep):
            "The Mac has \(Self.memory(max(0, free))) of memory free, and \(Self.memory(keep)) is kept for you"
        case .mustRunAlone(let id): "Runs alone the first time, after \(name(id))"
        case .beingMeasured(let id): "Waits while the memory use of \(name(id)) is measured"
        case .roomKeptFor(let id): "Waits so \(name(id)) gets enough room"
        case .nextBreak(let id): "Goes in at the next break of \(name(id))"
        case .closing(let id): "Waits for \(name(id)) to close and free its memory"
        case .onBreak(let id): "On a break for \(name(id))"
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
