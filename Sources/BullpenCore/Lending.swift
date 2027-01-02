import Foundation

/// A processor job whose program waits for the graphics chip, for a step inside it.
public struct GraphicsWish: Hashable, Sendable {
    public var job: JobID
    public var since: Date

    public init(job: JobID, since: Date) {
        self.job = job
        self.since = since
    }
}

extension Scheduler {
    /// Decides who may start, together with the processor jobs that may use the graphics chip for a step inside them.
    ///
    /// A step takes its turn with the jobs in line, by how long each has waited. One that somebody chose, or that is on a
    /// break, comes first. Only a job that really starts now can hold a step back. Otherwise the two could wait for each
    /// other, because the job around the step keeps its own place meanwhile.
    ///
    /// - Parameters:
    ///   - free: How many more graphics jobs there may be right now.
    ///   - evenIfHeld: While an update waits for the jobs around these steps to end, nothing else starts, but they have to.
    ///   - deciding: The decision when these jobs count as graphics jobs.
    public static func decide(
        lendingTo wishes: [GraphicsWish], free: Int, evenIfHeld: Bool = false,
        deciding: (_ lent: Set<JobID>) -> (QueueSnapshot, Decision)
    ) -> (lent: Set<JobID>, decision: Decision) {
        var lent: Set<JobID> = []
        var (snapshot, decision) = deciding(lent)
        guard snapshot.mac.hold == nil || evenIfHeld else { return (lent, decision) }
        for wish in wishes.sorted(by: { ($0.since, $0.job) < ($1.since, $1.job) }) {
            let ahead = snapshot.jobs.count { job in
                guard decision.start.contains(job.id), job.workload == .gpu else { return false }
                let isChosen = job.isOnBreak || job.placement == .first || job.placement == .byHand(.next)
                return isChosen || job.waitingSince <= wish.since
            }
            guard free - lent.count > ahead else { break }
            lent.insert(wish.job)
            (snapshot, decision) = deciding(lent)
        }
        return (lent, decision)
    }
}
