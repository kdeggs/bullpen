import Foundation

/// Decides which jobs may start, and tells every other job why it waits.
///
/// This is the only place that grants a start. It is a pure function of a `QueueSnapshot`, so the service can
/// call it as often as it likes: asking twice about the same moment gives the same answer.
public enum Scheduler {
    public struct Decision: Hashable, Sendable {
        /// Start these now, or carry on if they were on a break.
        public var start: [JobID] = []
        /// Of `start`, the ones that may draw only one frame, to learn how long the job takes.
        public var trials: Set<JobID> = []
        /// Of `start`, the quick jobs that go in while a long render is on a break, and that render. Their time
        /// counts toward its share.
        public var guests: [JobID: JobID] = [:]
        /// Ask these to stop after their current frame, and for whom.
        public var breaks: [JobID: JobID] = [:]
        /// Close these programs, which are on a break, to free memory for the job named.
        public var close: [JobID: JobID] = [:]
        /// Why every other job isn't rendering.
        public var waiting: [JobID: WaitReason] = [:]
        /// The job at the front with no room. The service remembers since when.
        public var front: JobID?
        /// Waiting and paused jobs, next one first. Jobs on hold come last.
        public var line: [JobID] = []

        public init() {}
    }

    public static func decide(_ snapshot: QueueSnapshot) -> Decision {
        var round = Round(snapshot)
        round.run()
        return round.decision
    }
}

private struct Round {
    let snapshot: QueueSnapshot
    let limits: Limits
    let jobs: [JobID: JobFacts]
    var decision = Scheduler.Decision()

    /// Rendering now, including the starts granted in this round.
    var rendering: [JobFacts]
    /// Memory still free once every running program has grown to its known need.
    var memory: Int64
    var graphicsJobs: Int
    /// Room set aside for the job at the front.
    var kept: (id: JobID, memory: Int64, graphics: Int)?

    init(_ snapshot: QueueSnapshot) {
        self.snapshot = snapshot
        limits = snapshot.limits
        jobs = Dictionary(snapshot.jobs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        rendering = jobs.values.filter(\.isRendering).sorted { $0.id < $1.id }
        memory = snapshot.mac.freeMemory - limits.memoryToKeepFree
        for job in rendering { memory -= Self.stillToTake(job) }
        graphicsJobs =
            snapshot.mac.outsideGraphicsJobs + rendering.count(where: { $0.workload == .graphics })
    }

    var isAutomatic: Bool { snapshot.order == .automatic }

    mutating func run() {
        let line = makeLine()
        decision.line = line.map(\.id)
        var blockedAhead: JobID?

        for job in line {
            if let reason = standingReason(job) {
                decision.waiting[job.id] = reason
                // It holds itself up, so the jobs behind it may pass, in a fixed order too.
                continue
            }
            if !isAutomatic, let ahead = blockedAhead {
                decision.waiting[job.id] = .turn(after: ahead)
                continue
            }
            if let guest = decision.close[job.id] {
                decision.waiting[job.id] = .onBreak(for: guest)
                continue
            }
            let host = quickHost(for: job)
            if let reason = roomReason(job, ignoringKeptRoom: host != nil) {
                if case .memory = reason, let closing = closePaused(for: job, behindIn: line) {
                    decision.waiting[job.id] = .closing(closing)
                    continue
                }
                decision.waiting[job.id] = reason
                if blockedAhead == nil, host == nil {
                    blockedAhead = job.id
                    if isTooBig(job) { blockedAhead = nil } else { becomeFront(job) }
                }
                continue
            }
            start(job, during: host)
        }
        if isAutomatic { askForBreaks(line) }
        nameHosts()
    }

    // MARK: The line

    /// Jobs that could start, next one first, then the ones on hold.
    ///
    /// A job on a break is the current render, so it comes before everything except the jobs breaks are for.
    func makeLine() -> [JobFacts] {
        let idle = jobs.values.filter { !$0.isRendering }
        func pick(_ keep: (JobFacts) -> Bool, by date: (JobFacts) -> Date) -> [JobFacts] {
            idle.filter(keep).sorted { (date($0), $0.id) < (date($1), $1.id) }
        }
        let paused = pick({ $0.isOnBreak }, by: \.waitingSince)
        let waiting = { (placement: Placement) in
            pick({ !$0.isOnBreak && $0.placement == placement }, by: \.waitingSince)
        }
        let next = pick({ !$0.isOnBreak && $0.placement == .byHand(.next) }, by: \.placedAt).reversed()
        let first = waiting(.first)
        let automatic = waiting(.automatic)
        let background = waiting(.background)

        var line: [JobFacts]
        if !isAutomatic {
            let added = (first + automatic + background).sorted {
                ($0.waitingSince, $0.id) < ($1.waitingSince, $1.id)
            }
            line = paused + next + added
        } else if paused.isEmpty {
            line = next + first + automatic + background
        } else {
            let guests = automatic.filter { quickHost(for: $0) != nil }
            // A paused background job gives way to everyone, so it goes back to its own place.
            let current = paused.filter { $0.placement != .background }
            let pausedBackground = paused.filter { $0.placement == .background }
            line = first + guests + current + next
            line += automatic.filter { job in !guests.contains { $0.id == job.id } }
            line += pausedBackground + background
        }

        // Jobs placed right behind another one. If that one has left the line, they are next.
        var behind = pick(
            { job in
                if case .byHand(.after) = job.placement { !job.isOnBreak } else { false }
            }, by: \.placedAt)
        let present = Set(line.map(\.id)).union(behind.map(\.id))
        var top =
            isAutomatic && !paused.isEmpty
            ? (line.lastIndex { $0.isOnBreak && $0.placement != .background } ?? -1) + 1 : 0
        while !behind.isEmpty {
            let ready = behind.firstIndex { job in
                guard case .byHand(.after(let other)) = job.placement else { return true }
                return !present.contains(other) || line.contains { $0.id == other }
            }
            // Two jobs placed behind each other would wait forever, so the first one goes on top.
            let job = behind.remove(at: ready ?? 0)
            if case .byHand(.after(let other)) = job.placement,
                let index = line.firstIndex(where: { $0.id == other })
            {
                line.insert(job, at: index + 1)
                if index < top { top += 1 }
            } else {
                line.insert(job, at: top)
                top += 1
            }
        }
        return line + pick({ !$0.isOnBreak && $0.placement == .byHand(.hold) }, by: \.waitingSince)
    }

    // MARK: Why a job can't start

    /// Reasons that have nothing to do with the other jobs' room.
    func standingReason(_ job: JobFacts) -> WaitReason? {
        if job.placement == .byHand(.hold), !job.isOnBreak { return .onHold }
        let unfinished = job.waitsFor.filter { jobs[$0] != nil }
        if !unfinished.isEmpty { return .jobs(unfinished.sorted()) }
        if let hold = snapshot.mac.hold { return .mac(hold) }
        if !job.isWithinSetHours { return .setHours }
        if let free = job.freeDisk, free < limits.lowestDiskSpace {
            return .disk(free: free, lowest: limits.lowestDiskSpace)
        }
        return nil
    }

    var mostMemory: Int64 { snapshot.mac.totalMemory - limits.memoryToKeepFree }

    func isTooBig(_ job: JobFacts) -> Bool { (job.memoryNeed ?? 0) > mostMemory }

    /// What it will still take on top of what it already holds.
    static func stillToTake(_ job: JobFacts) -> Int64 { max(0, (job.memoryNeed ?? 0) - job.memoryUsed) }

    func roomReason(_ job: JobFacts, ignoringKeptRoom: Bool) -> WaitReason? {
        if let need = job.memoryNeed, need > mostMemory { return .tooBig(needs: need, most: mostMemory) }
        if let unmeasured = rendering.first(where: { $0.memoryNeed == nil }) {
            return .beingMeasured(unmeasured.id)
        }

        let keep = ignoringKeptRoom ? nil : kept
        if job.workload == .graphics, graphicsJobs + (keep?.graphics ?? 0) >= limits.graphicsJobs {
            if graphicsJobs < limits.graphicsJobs, let keep { return .roomKeptFor(keep.id) }
            if let running = rendering.first(where: { $0.workload == .graphics }) {
                return .turn(after: running.id)
            }
            return .outsideRender
        }
        guard job.memoryNeed != nil else {
            if let running = rendering.first { return .mustRunAlone(running: running.id) }
            if let keep { return .roomKeptFor(keep.id) }
            return memory >= 0 ? nil : .memory(needs: 0, available: memory)
        }
        let need = Self.stillToTake(job)
        if need > memory { return .memory(needs: need, available: memory) }
        if let keep, need > memory - keep.memory { return .roomKeptFor(keep.id) }
        return nil
    }

    // MARK: Granting

    mutating func start(_ job: JobFacts, during host: JobID?) {
        decision.start.append(job.id)
        if let host {
            decision.guests[job.id] = host
            if job.forecast == .needsTrial { decision.trials.insert(job.id) }
        }
        rendering.append(job)
        memory -= Self.stillToTake(job)
        if job.workload == .graphics { graphicsJobs += 1 }
    }

    /// Remembers the first job without room. After it has waited long enough, its room is kept for it.
    ///
    /// Room is only kept while a job of ours is running and can give it back. Otherwise something outside
    /// Bullpen is in the way, and holding everyone else up wouldn't help.
    mutating func becomeFront(_ job: JobFacts) {
        decision.front = job.id
        let waited = job.frontSince.map { snapshot.now.timeIntervalSince($0) } ?? 0
        let byHand = if case .byHand = job.placement { true } else { false }
        guard !rendering.isEmpty, byHand || waited >= limits.frontPatience else { return }
        // If it only waits for a graphics render to end, that render's memory comes back with it.
        var returning: Int64 = 0
        if job.workload == .graphics, graphicsJobs >= limits.graphicsJobs {
            returning =
                rendering.filter { $0.workload == .graphics }
                .map { Self.stillToTake($0) + $0.memoryUsed }.min() ?? 0
        }
        kept = (job.id, max(0, Self.stillToTake(job) - returning), job.workload == .graphics ? 1 : 0)
    }

    // MARK: Breaks

    /// What a quick job may take in one go. A trial frame is stopped at the quick job limit, so it counts in full.
    func quickLength(_ job: JobFacts) -> Double? {
        guard job.placement == .automatic, !job.isOnBreak else { return nil }
        return switch job.forecast {
        case .seconds(let length): length <= limits.quickJob ? length : nil
        case .needsTrial: limits.quickJob
        case .unknown: nil
        }
    }

    func hasShare(_ host: JobFacts, for length: Double, closing: Bool) -> Bool {
        host.quickTimeGiven + length + (closing ? host.loadingTime : 0) <= limits.quickShare
    }

    /// The long render on a break that this quick job can go in for.
    func quickHost(for job: JobFacts) -> JobID? {
        guard isAutomatic, let length = quickLength(job), standingReason(job) == nil else { return nil }
        return jobs.values.filter { host in
            host.isOnBreak && !decision.start.contains(host.id) && host.placement != .background
                && host.workload == job.workload && hasShare(host, for: length, closing: false)
        }.map(\.id).min()
    }

    mutating func askForBreaks(_ line: [JobFacts]) {
        var asked = Set(rendering.filter { $0.phase == .rendering(breakAsked: true) }.map(\.id))
        for job in line where decision.waiting[job.id] != nil {
            guard standingReason(job) == nil, !isTooBig(job), let room = decision.waiting[job.id] else {
                continue
            }
            if case .closing = room { continue }
            let hosts = rendering.filter { host in
                !decision.start.contains(host.id) && host.canBreak && mayInterrupt(job, host)
                    && wouldFit(job, without: host)
            }
            // Take the least important render, and one already stopping before any other.
            let best = hosts.min { a, b in rank(a, asked) < rank(b, asked) }
            guard let host = best else { continue }
            decision.waiting[job.id] = .nextBreak(of: host.id)
            // One break makes room for one job. The others keep their reason until they are looked at again.
            guard decision.breaks[host.id] == nil else { continue }
            decision.breaks[host.id] = job.id
            asked.insert(host.id)
        }
    }

    private func rank(_ host: JobFacts, _ asked: Set<JobID>) -> (Int, Int, Int) {
        (asked.contains(host.id) ? 0 : 1, host.placement == .background ? 0 : 1, -host.id.number)
    }

    func mayInterrupt(_ job: JobFacts, _ host: JobFacts) -> Bool {
        if job.isOnBreak { return host.placement == .background && job.placement != .background }
        if job.placement == .first { return host.placement != .first }
        if host.placement == .background { return job.placement != .background }
        guard host.placement != .first, let length = quickLength(job) else { return false }
        if case .seconds(let left) = host.forecast, left <= limits.quickJob { return false }
        let mustClose = !fitsBeside(job, loaded: host)
        return hasShare(host, for: length, closing: mustClose)
    }

    /// Whether there is memory for the job while the paused program stays open.
    func fitsBeside(_ job: JobFacts, loaded host: JobFacts) -> Bool {
        guard job.memoryNeed != nil else { return false }
        return Self.stillToTake(job) <= memory + Self.stillToTake(host)
    }

    /// Whether the job could start if this render stopped, and its program closed if need be.
    func wouldFit(_ job: JobFacts, without host: JobFacts) -> Bool {
        let others = rendering.filter { $0.id != host.id }
        if others.contains(where: { $0.memoryNeed == nil }) { return false }
        let graphics = graphicsJobs - (host.workload == .graphics ? 1 : 0)
        if job.workload == .graphics, graphics >= limits.graphicsJobs { return false }
        let released = memory + Self.stillToTake(host) + host.memoryUsed
        guard job.memoryNeed != nil else { return others.isEmpty && released >= 0 }
        return Self.stillToTake(job) <= released
    }

    /// Closes paused programs that come after this job in line, if their memory is what it lacks.
    mutating func closePaused(for job: JobFacts, behindIn line: [JobFacts]) -> JobID? {
        guard let place = line.firstIndex(where: { $0.id == job.id }) else { return nil }
        let length = quickLength(job)
        var freed = memory
        var closing: [JobID] = []
        for host in line[place...].reversed() where host.phase == .onBreak(loaded: true) {
            if host.placement != .background, job.placement != .first, let length,
                !hasShare(host, for: length, closing: true)
            {
                continue
            }
            guard Self.stillToTake(job) > freed else { break }
            freed += host.memoryUsed
            closing.append(host.id)
        }
        guard Self.stillToTake(job) <= freed, let host = closing.first else { return nil }
        for id in closing { decision.close[id] = job.id }
        return host
    }

    /// Jobs on a break say who they are waiting for.
    mutating func nameHosts() {
        for job in jobs.values where job.isOnBreak && decision.waiting[job.id] != nil {
            switch decision.waiting[job.id] {
            case .turn(let guest)?, .beingMeasured(let guest)?, .mustRunAlone(let guest)?:
                decision.waiting[job.id] = .onBreak(for: guest)
            case .closing?, .nextBreak?, .mac?, .setHours?, .disk?, .jobs?: break
            default: decision.waiting[job.id] = .onBreak(for: nil)
            }
        }
    }
}
