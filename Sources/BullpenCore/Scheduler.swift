import Foundation

/// Decides which jobs may start, and tells every other job why it waits.
///
/// This is the only place that grants a start. It is a pure function of a `QueueSnapshot`, so the service can
/// call it as often as it likes: asking twice about the same moment gives the same answer.
///
/// The service should ask again whenever something changes. After closing a program, it waits for that program to
/// exit and reads the free memory again first.
public enum Scheduler {
    public struct Decision: Hashable, Sendable {
        /// Start these now, or carry on if they were on a break.
        public var start: [JobID] = []
        /// Of `start`, the ones that may draw only one frame, to learn how long the job takes.
        public var trials: Set<JobID> = []
        /// Of `start`, the quick jobs that hold up a long render on a break, and that render.
        public var guests: [JobID: JobID] = [:]
        /// Renders that should stop after their current frame, and for whom. This is the whole list each time:
        /// a render that was asked earlier and isn't here any more should carry on.
        public var breaks: [JobID: JobID] = [:]
        /// Close these programs, which are on a break, to free memory for the job named.
        public var close: [JobID: JobID] = [:]
        /// Why every other job isn't rendering.
        public var waiting: [JobID: WaitReason] = [:]
        /// The job whose patience is running: first in line without room, and not placed there by anyone.
        public var front: JobID?
        /// Waiting and paused jobs, next one first. Jobs on hold come last.
        public var line: [JobID] = []

        public init() {}
    }

    public static func decide(_ snapshot: QueueSnapshot) -> Decision {
        var round = Round(snapshot)
        round.grant()
        if snapshot.order == .automatic {
            BreakPlanner(snapshot: snapshot, round: round).plan(&round.decision)
        }
        return round.decision
    }
}

// MARK: - Granting

/// One pass over the line that hands out the room there is right now.
private struct Round {
    /// Room set aside for a job that can't start yet.
    struct Kept {
        var id: JobID
        var memory: Int64
        var graphics: Int
        /// The job must run alone, so nothing may start.
        var alone: Bool
        /// Renders are stopping for it right now.
        var isPromised = false
    }

    let snapshot: QueueSnapshot
    let limits: Limits
    let jobs: [JobID: JobFacts]
    var decision = Scheduler.Decision()

    /// Rendering now, including the starts granted in this round.
    var rendering: [JobFacts]
    /// Memory still free once every running program has grown to its known need.
    var memory: Int64
    var graphicsJobs: Int
    var kept: [Kept] = []

    init(_ snapshot: QueueSnapshot) {
        self.snapshot = snapshot
        limits = snapshot.limits
        jobs = Dictionary(snapshot.jobs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        rendering = jobs.values.filter(\.isRendering).sorted { $0.id < $1.id }
        memory =
            snapshot.mac.freeMemory - limits.memoryToKeepFree - rendering.reduce(0) { $0 + $1.stillToTake }
        graphicsJobs = snapshot.mac.outsideGraphicsJobs + rendering.count(where: { $0.workload == .graphics })
    }

    var isAutomatic: Bool { snapshot.order == .automatic }

    mutating func grant() {
        keepRoomForAskedBreaks()
        let line = makeLine()
        decision.line = line.map(\.id)
        var blockedAhead: JobID?

        for (place, job) in line.enumerated() {
            if let reason = standingReason(job) {
                // It holds itself up, so the jobs behind it may pass, in a fixed order too.
                decision.waiting[job.id] = reason
            } else if let other = decision.close[job.id] {
                decision.waiting[job.id] = .onBreak(for: other)
            } else if !isAutomatic, let ahead = blockedAhead {
                decision.waiting[job.id] = .turn(after: ahead)
            } else if let reason = roomReason(job) {
                if let closing = closePaused(for: job, reason, behind: line[(place + 1)...]) {
                    decision.waiting[job.id] = .closing(closing)
                    blockedAhead = blockedAhead ?? job.id
                } else {
                    decision.waiting[job.id] = reason
                    if !isTooBig(job) {
                        blockedAhead = blockedAhead ?? job.id
                        keepRoom(for: job)
                    }
                }
            } else {
                start(job)
            }
        }
        // A render that carries on beside a quick job isn't held up by it.
        for (guest, host) in decision.guests where decision.start.contains(host) {
            decision.guests[guest] = nil
            decision.trials.remove(guest)
        }
        namePausedReasons()
    }

    // MARK: The line

    /// Jobs that could start, next one first, then the ones on hold.
    ///
    /// A job on a break is the current render, so it comes before everything except the jobs breaks are for.
    func makeLine() -> [JobFacts] {
        let idle = jobs.values.filter { !$0.isRendering }
        func pick(by date: KeyPath<JobFacts, Date> = \.waitingSince, _ keep: (JobFacts) -> Bool) -> [JobFacts]
        {
            idle.filter(keep).sorted { ($0[keyPath: date], $0.id) < ($1[keyPath: date], $1.id) }
        }
        func waiting(_ placement: Placement) -> [JobFacts] {
            pick { !$0.isOnBreak && $0.placement == placement }
        }

        let paused = pick { $0.isOnBreak }
        let next = pick(by: \.placedAt) { !$0.isOnBreak && $0.placement == .byHand(.next) }.reversed()
        let first = waiting(.first)
        let automatic = waiting(.automatic)
        let background = waiting(.background)
        var line: [JobFacts]
        /// Where a job goes when the one it was placed behind is already rendering or gone.
        var top: Int
        if isAutomatic {
            let guests = automatic.filter { quickHost(for: $0) != nil }
            // A paused background job gives way to everyone, so it goes back to its own place.
            let current = paused.filter { $0.placement != .background }
            line = current.isEmpty ? next + first + guests : first + guests + current + next
            top = current.isEmpty ? 0 : first.count + guests.count + current.count
            line += automatic.filter { job in !guests.contains { $0.id == job.id } }
            line += paused.filter { $0.placement == .background } + background
        } else {
            line = paused + next
            line += (first + automatic + background).sorted {
                ($0.waitingSince, $0.id) < ($1.waitingSince, $1.id)
            }
            top = paused.count
        }
        line += waiting(.byHand(.hold))

        var behind = pick(by: \.placedAt) { !$0.isOnBreak && $0.target != nil }
        while !behind.isEmpty {
            // One whose target is still to be placed waits. In a loop nobody is ready, so the first one goes on top.
            let ready = behind.firstIndex { job in !behind.contains { $0.id == job.target } } ?? 0
            let job = behind.remove(at: ready)
            if let index = line.firstIndex(where: { $0.id == job.target }) {
                line.insert(job, at: index + 1)
                if index < top { top += 1 }
            } else {
                line.insert(job, at: top)
                top += 1
            }
        }
        return line
    }

    // MARK: Why a job can't start

    /// Reasons that have nothing to do with room.
    func standingReason(_ job: JobFacts) -> WaitReason? {
        if job.placement == .byHand(.hold), !job.isOnBreak { return .onHold }
        let unfinished = job.waitsFor.filter { jobs[$0] != nil }
        if !unfinished.isEmpty { return .jobs(unfinished.sorted()) }
        if let hold = snapshot.mac.hold { return .mac(hold) }
        if !job.isWithinSetHours { return .setHours }
        if let free = job.freeDisk, free < limits.lowestDiskSpace {
            return .disk(free: free, lowest: limits.lowestDiskSpace)
        }
        // Right behind another job means not before it.
        if !job.isOnBreak, let target = job.target.flatMap({ jobs[$0] }), !target.isRendering, !isInLoop(job)
        {
            return .turn(after: target.id)
        }
        return nil
    }

    /// Whether jobs placed behind each other lead back to this one.
    func isInLoop(_ job: JobFacts) -> Bool {
        var seen: Set<JobID> = []
        var current = job.target
        while let id = current, seen.insert(id).inserted {
            if id == job.id { return true }
            current = jobs[id]?.target
        }
        return false
    }

    var mostMemory: Int64 { snapshot.mac.totalMemory - limits.memoryToKeepFree }

    func isTooBig(_ job: JobFacts) -> Bool { (job.memoryNeed ?? 0) > mostMemory }

    func roomReason(_ job: JobFacts) -> WaitReason? {
        if let need = job.memoryNeed, need > mostMemory { return .tooBig(needs: need, most: mostMemory) }
        if let unmeasured = rendering.first(where: { $0.memoryNeed == nil }) {
            return .beingMeasured(unmeasured.id)
        }

        let others = kept.filter { $0.id != job.id }
        if job.workload == .graphics {
            if graphicsJobs >= limits.graphicsJobs {
                let running = rendering.first { $0.workload == .graphics }
                return running.map { .turn(after: $0.id) } ?? .outsideRender
            }
            if graphicsJobs + others.reduce(0, { $0 + $1.graphics }) >= limits.graphicsJobs,
                let keep = others.first(where: { $0.graphics > 0 })
            {
                return .roomKeptFor(keep.id)
            }
        }
        if job.memoryNeed == nil {
            let open = jobs.values.filter {
                $0.isLoaded && $0.id != job.id && !decision.start.contains($0.id)
            }
            if let running = rendering.first ?? open.min(by: { $0.id < $1.id }) {
                return .mustRunAlone(running: running.id)
            }
            if memory < 0 { return .lowMemory(free: snapshot.mac.freeMemory, keep: limits.memoryToKeepFree) }
        }
        if let keep = others.first(where: { $0.alone || job.memoryNeed == nil }) {
            return .roomKeptFor(keep.id)
        }
        // Carrying on with a program that already holds its memory takes nothing new. But if another render is still
        // stopping for the same job, this one has to stay stopped too.
        let need = job.stillToTake
        if need == 0 {
            return others.first { $0.isPromised && $0.memory > memory }.map { .roomKeptFor($0.id) }
        }
        if need > memory { return .memory(needs: need, available: memory) }
        if need > memory - others.reduce(0, { $0 + $1.memory }),
            let keep = others.first(where: { $0.memory > 0 })
        {
            return .roomKeptFor(keep.id)
        }
        return nil
    }

    // MARK: Handing out and keeping room

    mutating func start(_ job: JobFacts) {
        decision.start.append(job.id)
        if let host = quickHost(for: job) {
            decision.guests[job.id] = host
            if job.forecast == .needsTrial { decision.trials.insert(job.id) }
        }
        rendering.append(job)
        memory -= job.stillToTake
        if job.workload == .graphics { graphicsJobs += 1 }
    }

    /// Keeps room for a job that found none.
    ///
    /// The current render, Go first and next in line get it at once, because someone chose them. The first of the
    /// others gets it after it has waited long enough. Room is only kept while a job of ours is running and can give
    /// it back. Otherwise something outside Bullpen is in the way, and holding everyone up wouldn't help.
    mutating func keepRoom(for job: JobFacts) {
        let isChosen = job.isOnBreak || job.placement == .first || job.placement == .byHand(.next)
        if !isChosen {
            guard decision.front == nil, quickHost(for: job) == nil else { return }
            decision.front = job.id
            guard let since = job.frontSince, snapshot.now.timeIntervalSince(since) >= limits.frontPatience
            else {
                return
            }
        }
        guard !rendering.isEmpty, !kept.contains(where: { $0.id == job.id }) else { return }
        // If it only waits for a graphics render to end, that render's memory comes back with it.
        var returning: Int64 = 0
        if job.workload == .graphics, graphicsJobs >= limits.graphicsJobs {
            returning =
                rendering.filter { $0.workload == .graphics }.map { $0.stillToTake + $0.memoryUsed }.min()
                ?? 0
        }
        keep(job, returning: returning)
    }

    private mutating func keep(_ job: JobFacts, returning: Int64) {
        kept.append(
            Kept(
                id: job.id, memory: max(0, job.stillToTake - returning),
                graphics: job.workload == .graphics ? 1 : 0,
                alone: job.memoryNeed == nil))
    }

    /// Breaks were asked for, so the room they make is spoken for.
    private mutating func keepRoomForAskedBreaks() {
        var stopping: [JobID: [JobFacts]] = [:]
        for host in rendering {
            if case .rendering(let id?) = host.phase { stopping[id, default: []].append(host) }
        }
        for (id, hosts) in stopping.sorted(by: { $0.key < $1.key }) {
            guard let job = jobs[id], !job.isRendering, standingReason(job) == nil else { continue }
            keep(job, returning: hosts.reduce(0) { $0 + $1.stillToTake + $1.memoryUsed })
            kept[kept.count - 1].isPromised = true
            if hosts.contains(where: { $0.workload == .graphics }) { kept[kept.count - 1].graphics = 0 }
        }
    }

    // MARK: Quick jobs

    /// What a quick job may take in one go. A trial frame is stopped at the quick job limit, so it counts in full.
    func quickLength(_ job: JobFacts) -> Double? {
        guard isAutomatic, job.placement == .automatic, !job.isOnBreak else { return nil }
        return switch job.forecast {
        case .seconds(let length): length <= limits.quickJob ? length : nil
        case .needsTrial: limits.quickJob
        case .unknown: nil
        }
    }

    func hasShare(_ host: JobFacts, for length: Double, closing: Bool = false) -> Bool {
        host.quickTimeGiven + length + (closing ? host.loadingTime : 0) <= limits.quickShare
    }

    /// The long render on a break that this quick job can go in for.
    func quickHost(for job: JobFacts) -> JobID? {
        guard let length = quickLength(job), standingReason(job) == nil else { return nil }
        return jobs.values.filter {
            $0.isOnBreak && $0.placement != .background && standingReason($0) == nil
                && hasShare($0, for: length)
        }.map(\.id).min()
    }

    // MARK: Closing programs

    /// Closes paused programs if their memory is all this job lacks. Only programs behind it in line, or ones that
    /// can't carry on anyway, may be closed.
    private mutating func closePaused(for job: JobFacts, _ reason: WaitReason, behind: ArraySlice<JobFacts>)
        -> JobID?
    {
        let isAlone: Bool
        switch reason {
        case .memory: isAlone = false
        case .mustRunAlone where rendering.isEmpty: isAlone = true
        default: return nil
        }
        let length = quickHost(for: job) == nil ? nil : quickLength(job)
        let open = jobs.values.filter { $0.isLoaded && $0.id != job.id && !decision.start.contains($0.id) }
        let entitled = Set(behind.map(\.id))
        let place = Dictionary(uniqueKeysWithValues: decision.line.enumerated().map { ($1, $0) })
        let candidates = open.filter {
            decision.close[$0.id] == nil && mayClose($0, behind: entitled, quickLength: length)
        }
        .sorted { (place[$0.id] ?? 0) > (place[$1.id] ?? 0) }

        var closing: [JobFacts] = []
        var freed: Int64 = 0
        if isAlone {
            guard candidates.count == open.count, kept.allSatisfy({ $0.id == job.id }) else { return nil }
            closing = candidates
        } else {
            let available = memory - kept.filter { $0.id != job.id }.reduce(0) { $0 + $1.memory }
            for host in candidates where job.stillToTake > available + freed {
                freed += host.memoryUsed
                closing.append(host)
            }
            guard job.stillToTake <= available + freed else { return nil }
        }
        guard let host = closing.first else { return nil }
        for other in closing { decision.close[other.id] = job.id }
        kept.removeAll { $0.id == job.id }
        keep(job, returning: freed)
        return host.id
    }

    private func mayClose(_ host: JobFacts, behind: Set<JobID>, quickLength length: Double?) -> Bool {
        if standingReason(host) != nil { return true }
        guard behind.contains(host.id) else { return false }
        guard let length, host.placement != .background else { return true }
        return hasShare(host, for: length, closing: true)
    }

    /// Jobs on a break say who they are waiting for.
    private mutating func namePausedReasons() {
        for job in jobs.values where job.isOnBreak {
            switch decision.waiting[job.id] {
            case .turn(let other)?, .beingMeasured(let other)?, .mustRunAlone(let other)?,
                .roomKeptFor(let other)?:
                decision.waiting[job.id] = .onBreak(for: other)
            default: break
            }
        }
    }
}

extension JobFacts {
    /// The job it was placed right behind.
    fileprivate var target: JobID? {
        if case .byHand(.after(let id)) = placement { id } else { nil }
    }
}

// MARK: - Breaks

/// Finds renders worth pausing. Before asking for a break, it runs the next round as if the render had stopped, so a
/// break is only asked for when the job it is for will really start. It plans for one job at a time, because two breaks
/// that need each other's room could both be wasted.
private struct BreakPlanner {
    let snapshot: QueueSnapshot
    let round: Round

    func plan(_ decision: inout Scheduler.Decision) {
        // What the queue looks like after this round.
        var ahead = snapshot
        for index in ahead.jobs.indices where decision.start.contains(ahead.jobs[index].id) {
            let id = ahead.jobs[index].id
            ahead.jobs[index].phase = .rendering(breakFor: nil)
            ahead.jobs[index].guestOf = decision.guests[id]
        }
        for id in decision.line {
            guard let job = round.jobs[id], let reason = decision.waiting[id],
                round.standingReason(job) == nil,
                !round.isTooBig(job)
            else { continue }
            if case .closing = reason { continue }
            let hosts = ahead.jobs.filter { host in
                host.isRendering && host.canBreak && host.guestOf == nil && !decision.start.contains(host.id)
                    && mayInterrupt(job, host)
            }.sorted { rank($0) < rank($1) }
            guard let (pausing, after) = smallestBreak(for: job, from: hosts, in: ahead) else { continue }
            for host in pausing { decision.breaks[host] = id }
            decision.waiting[id] = .nextBreak(of: pausing[0])
            // The others now wait for this job, not for the render it replaces.
            for (other, reason) in Self.settle(after).decision.waiting {
                switch decision.waiting[other] {
                case .turn?, .memory?: decision.waiting[other] = reason
                default: break
                }
            }
            return
        }
    }

    /// Prefers a render that was already asked, then a background one, then the newest.
    private func rank(_ host: JobFacts) -> (Int, Int, Int) {
        let wasAsked = if case .rendering(.some) = host.phase { true } else { false }
        return (wasAsked ? 0 : 1, host.placement == .background ? 0 : 1, -host.id.number)
    }

    /// Whether this job is important enough to pause that render. Whether it helps is tried separately.
    private func mayInterrupt(_ job: JobFacts, _ host: JobFacts) -> Bool {
        if job.placement == .byHand(.after(host.id)) { return false }
        if job.placement == .first { return host.placement != .first }
        if host.placement == .background { return job.placement != .background }
        guard host.placement != .first, let length = round.quickLength(job) else { return false }
        if case .seconds(let left) = host.forecast, left <= round.limits.quickJob { return false }
        return round.hasShare(host, for: length)
    }

    private func smallestBreak(for job: JobFacts, from hosts: [JobFacts], in ahead: QueueSnapshot)
        -> ([JobID], QueueSnapshot)?
    {
        for host in hosts {
            if let after = started(job, pausing: [host.id], in: ahead) { return ([host.id], after) }
        }
        // A quick job isn't worth stopping several renders for.
        guard hosts.count > 1, round.quickLength(job) == nil else { return nil }
        var pausing = hosts.map(\.id)
        guard var after = started(job, pausing: pausing, in: ahead) else { return nil }
        for host in pausing.reversed() where pausing.count > 1 {
            let fewer = pausing.filter { $0 != host }
            if let still = started(job, pausing: fewer, in: ahead) { (pausing, after) = (fewer, still) }
        }
        return (pausing, after)
    }

    /// The queue once these renders have stopped, if the job starts then.
    private func started(_ job: JobFacts, pausing: [JobID], in ahead: QueueSnapshot) -> QueueSnapshot? {
        var after = ahead
        for index in after.jobs.indices {
            if pausing.contains(after.jobs[index].id) { after.jobs[index].phase = .onBreak(loaded: true) }
        }
        let settled = Self.settle(after)
        guard settled.decision.start.contains(job.id) else { return nil }
        // Only the job and the paused renders are carried forward. The rest is decided when the time comes.
        after = settled.snapshot
        for index in after.jobs.indices where after.jobs[index].id == job.id {
            after.jobs[index].phase = .rendering(breakFor: nil)
            after.jobs[index].guestOf = settled.decision.guests[job.id]
        }
        return after
    }

    /// Runs a round, and one more if it closed programs to make room.
    private static func settle(_ snapshot: QueueSnapshot) -> (
        decision: Scheduler.Decision, snapshot: QueueSnapshot
    ) {
        var round = Round(snapshot)
        round.grant()
        guard !round.decision.close.isEmpty else { return (round.decision, snapshot) }
        var closed = snapshot
        for index in closed.jobs.indices where round.decision.close[closed.jobs[index].id] != nil {
            closed.jobs[index].phase = .onBreak(loaded: false)
            closed.mac.freeMemory += closed.jobs[index].memoryUsed
            closed.jobs[index].memoryUsed = 0
        }
        for index in closed.jobs.indices where round.decision.start.contains(closed.jobs[index].id) {
            closed.jobs[index].phase = .rendering(breakFor: nil)
        }
        var next = Round(closed)
        next.grant()
        next.decision.start += round.decision.start
        return (next.decision, closed)
    }
}
