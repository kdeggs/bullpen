import Foundation

/// When each job in the queue should be done, if nothing else happens.
///
/// GPU jobs take the places there are, one after the other. CPU jobs run beside them.
public struct FinishPlan: Hashable, Sendable {
    public struct Job: Hashable, Sendable {
        public var id: JobID
        /// Seconds left to render. Nil if nobody knows.
        public var rest: ClosedRange<Double>?
        public var workload: Workload
        public var waitsFor: Set<JobID>
        /// Whether it only renders within the hours the owner has set.
        public var keepsHours: Bool

        public init(
            id: JobID, rest: ClosedRange<Double>?, workload: Workload, waitsFor: Set<JobID> = [],
            keepsHours: Bool = false
        ) {
            self.id = id
            self.rest = rest
            self.workload = workload
            self.waitsFor = waitsFor
            self.keepsHours = keepsHours
        }
    }

    public private(set) var finish: [JobID: ClosedRange<Date>] = [:]
    /// Jobs that nobody can say this for: without an estimate, or behind one without.
    public private(set) var unknown: Set<JobID> = []

    /// - Parameters:
    ///   - jobs: What is rendering, then the rest in the order of the line.
    ///   - withinHours: When something ends that starts at a moment and takes so many seconds within the set hours.
    public init(
        _ jobs: [Job], places: Int, from start: Date, withinHours: (Date, Double) -> Date
    ) {
        let soonest = Self.ends(jobs, places, start, withinHours, \.lowerBound)
        let latest = Self.ends(jobs, places, start, withinHours, \.upperBound)
        for job in jobs {
            if let first = soonest[job.id], let last = latest[job.id] {
                finish[job.id] = min(first, last)...max(first, last)
            } else {
                unknown.insert(job.id)
            }
        }
    }

    private static func ends(
        _ jobs: [Job], _ places: Int, _ start: Date, _ withinHours: (Date, Double) -> Date,
        _ side: KeyPath<ClosedRange<Double>, Double>
    ) -> [JobID: Date] {
        var ends: [JobID: Date] = [:]
        // When each place is free again. Behind a job that nobody can estimate, a place never is.
        var free = Array(repeating: Optional(start), count: max(1, places))
        let all = Set(jobs.map(\.id))
        for job in jobs {
            let before = job.waitsFor.map { ends[$0] ?? (all.contains($0) ? nil : start) }
            var began = before.contains { $0 == nil } ? nil : before.compactMap(\.self).max() ?? start
            let place =
                job.workload == .gpu
                ? free.indices.min { (free[$0] ?? .distantFuture) < (free[$1] ?? .distantFuture) } : nil
            if let place { began = began.flatMap { began in free[place].map { max(began, $0) } } }
            let end = began.flatMap { began in
                job.rest.map {
                    let seconds = $0[keyPath: side]
                    return job.keepsHours ? withinHours(began, seconds) : began.addingTimeInterval(seconds)
                }
            }
            // One that waits for something unknown doesn't have its place yet.
            if let place, began != nil { free[place] = end }
            ends[job.id] = end
        }
        return ends
    }
}
