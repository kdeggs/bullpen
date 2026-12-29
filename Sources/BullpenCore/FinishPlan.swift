import Foundation

/// When each job in the queue should be done, if nothing else happens.
///
/// It goes through the queue the way the scheduler will: when a place on the GPU is free, the first job in line that may
/// start takes it. CPU jobs run beside them.
public struct FinishPlan: Hashable, Sendable {
    public struct Job: Hashable, Sendable {
        public var id: JobID
        /// Seconds left to render. Nil if nobody knows.
        public var rest: ClosedRange<Double>?
        public var workload: Workload
        public var isRendering: Bool
        public var waitsFor: Set<JobID>

        public init(
            id: JobID, rest: ClosedRange<Double>?, workload: Workload, isRendering: Bool = false,
            waitsFor: Set<JobID> = []
        ) {
            self.id = id
            self.rest = rest
            self.workload = workload
            self.isRendering = isRendering
            self.waitsFor = waitsFor
        }
    }

    /// The part of the day for long renders.
    public struct Hours: Sendable {
        /// Renders with more seconds left than this keep to the hours. The last part of one goes on past their end.
        public var longRender: Double
        /// The next moment within the hours, which can be the one that was given.
        public var opening: @Sendable (Date) -> Date
        /// When so many seconds within the hours are over.
        public var end: @Sendable (_ from: Date, _ after: Double) -> Date

        public init(
            longRender: Double, opening: @escaping @Sendable (Date) -> Date,
            end: @escaping @Sendable (Date, Double) -> Date
        ) {
            self.longRender = longRender
            self.opening = opening
            self.end = end
        }
    }

    public private(set) var finish: [JobID: ClosedRange<Date>] = [:]

    /// - Parameters:
    ///   - jobs: In the order of the line.
    ///   - stuck: Jobs that aren't in `jobs`, because nobody knows when they go on. What waits for them doesn't either.
    public init(_ jobs: [Job], stuck: Set<JobID> = [], places: Int, from start: Date, hours: Hours? = nil) {
        let soonest = Run(jobs, stuck, places, start, hours, \.lowerBound).ends
        let latest = Run(jobs, stuck, places, start, hours, \.upperBound).ends
        for job in jobs {
            if let first = soonest[job.id] ?? nil, let last = latest[job.id] ?? nil {
                finish[job.id] = min(first, last)...max(first, last)
            }
        }
    }

    /// Leaves out a job that ends before it is done, because somebody stops it.
    public mutating func forget(_ id: JobID) { finish[id] = nil }

    /// Goes through the queue once, with the shortest or the longest time of each job.
    private struct Run {
        /// Nil for a job that nobody can say this for.
        private(set) var ends: [JobID: Date?] = [:]
        /// When each place is free. Behind a job that nobody can estimate, one never is.
        private var free: [Date?]
        private let start: Date
        private let hours: Hours?
        private let side: KeyPath<ClosedRange<Double>, Double>

        init(
            _ jobs: [Job], _ stuck: Set<JobID>, _ places: Int, _ start: Date, _ hours: Hours?,
            _ side: KeyPath<ClosedRange<Double>, Double>
        ) {
            (self.start, self.hours, self.side) = (start, hours, side)
            free = []
            for job in jobs where job.isRendering {
                let end = end(of: job, from: start)
                ends[job.id] = .some(end)
                if job.workload == .gpu { free.append(end) }
            }
            while free.count < max(1, places) { free.append(start) }

            let all = Set(jobs.map(\.id))
            var left = jobs.filter { !$0.isRendering }
            while !left.isEmpty {
                var next: (index: Int, begins: Date)?
                var isOver: Set<Int> = []
                let place = free.indices.filter { free[$0] != nil }.min { free[$0]! < free[$1]! }
                for (index, job) in left.enumerated() {
                    let before = job.waitsFor.map {
                        ends[$0] ?? (all.contains($0) || stuck.contains($0) ? nil : start)
                    }
                    let isOpen = job.waitsFor.contains { ends[$0] == nil && all.contains($0) }
                    if isOpen { continue }
                    guard !before.contains(where: { $0 == nil }) else {
                        ends[job.id] = .some(nil)
                        isOver.insert(index)
                        continue
                    }
                    let ready = before.compactMap(\.self).max() ?? start
                    if job.workload != .gpu {
                        ends[job.id] = .some(end(of: job, from: begin(job, ready)))
                        isOver.insert(index)
                    } else if let place, let free = free[place] {
                        let begins = begin(job, max(ready, free))
                        if next.map({ begins < $0.begins }) ?? true { next = (index, begins) }
                    }
                }
                if isOver.isEmpty, let place, let next {
                    let end = end(of: left[next.index], from: next.begins)
                    ends[left[next.index].id] = .some(end)
                    free[place] = end
                    isOver.insert(next.index)
                }
                // What is left waits for itself, or for a place that is never free.
                if isOver.isEmpty { return }
                left = left.enumerated().filter { !isOver.contains($0.offset) }.map(\.element)
            }
        }

        private func isLong(_ seconds: Double) -> Bool { hours.map { seconds > $0.longRender } ?? false }

        private func begin(_ job: Job, _ moment: Date) -> Date {
            guard let hours, let rest = job.rest, isLong(rest[keyPath: side]) else { return moment }
            return hours.opening(moment)
        }

        private func end(of job: Job, from moment: Date) -> Date? {
            guard let seconds = job.rest?[keyPath: side] else { return nil }
            guard let hours, isLong(seconds) else { return moment.addingTimeInterval(seconds) }
            // The scheduler lets the last part run on.
            return hours.end(moment, seconds - hours.longRender).addingTimeInterval(hours.longRender)
        }
    }
}
