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
        /// Of `start`, the ones that may render only one frame, to learn how long the job takes.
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
        var current = snapshot
        while true {
            let decision = decideOnce(current)
            // A render that isn't asked to stop for the same job as before gives that job no room, so decide again
            // without counting on it. This ends, because there are fewer such renders each time.
            var isSettled = true
            for index in current.jobs.indices {
                let job = current.jobs[index]
                guard case .rendering(let other?) = job.phase, decision.breaks[job.id] != other else {
                    continue
                }
                current.jobs[index].phase = .rendering(breakFor: nil)
                isSettled = false
            }
            if isSettled { return decision }
        }
    }

    private static func decideOnce(_ snapshot: QueueSnapshot) -> Decision {
        let round = Round.granted(snapshot)
        guard snapshot.order == .automatic else { return round.decision }
        let planner = BreakPlanner(snapshot: snapshot, round: round)
        // Don't start a job only to stop it again for a better one that a break lets in.
        if let (other, inTheWay) = planner.startsInTheWay() {
            let without = Round.granted(snapshot, withholding: inTheWay, for: other)
            let decision = BreakPlanner(snapshot: snapshot, round: without).planned()
            if decision.breaks.values.contains(other) { return decision }
        }
        return planner.planned()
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
    /// Jobs that may not start in this round, and the better one that a break is planned for.
    let withheld: Set<JobID>
    let better: JobID?
    /// Quick jobs that hold nobody up, so they wait their turn like any other.
    let plainQuickJobs: Set<JobID>

    /// Hands out the room there is. A quick job goes ahead of others only if it holds up a paused render. If that
    /// render can carry on beside it, the round is done again without the privilege.
    static func granted(
        _ snapshot: QueueSnapshot, withholding withheld: Set<JobID> = [], for better: JobID? = nil
    ) -> Round {
        var plain: Set<JobID> = []
        while true {
            var round = Round(snapshot, withheld: withheld, better: better, plainQuickJobs: plain)
            round.grant()
            let needless = round.decision.guests.filter { round.decision.start.contains($0.value) }
            if needless.isEmpty { return round }
            plain.formUnion(needless.keys)
        }
    }

    private init(
        _ snapshot: QueueSnapshot, withheld: Set<JobID>, better: JobID?, plainQuickJobs: Set<JobID>
    ) {
        self.snapshot = snapshot
        self.withheld = withheld
        self.better = better
        self.plainQuickJobs = plainQuickJobs
        limits = snapshot.limits
        jobs = Dictionary(snapshot.jobs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        rendering = jobs.values.filter(\.isRendering).sorted { $0.id < $1.id }
        memory =
            snapshot.mac.freeMemory - limits.memoryToKeepFree - rendering.reduce(0) { $0 + $1.stillToTake }
            - snapshot.fromBefore.reduce(0) { $0 + $1.stillToTake }
        graphicsJobs = snapshot.mac.outsideGraphicsJobs + rendering.count(where: { $0.workload == .gpu })
    }

    var isAutomatic: Bool { snapshot.order == .automatic }

    private mutating func grant() {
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
                // Its program closes now, but it goes on right after the break. So it needs room for all of its memory.
                var closed = job
                closed.phase = .onBreak(loaded: false)
                closed.memoryUsed = 0
                keepRoom(for: closed)
            } else if !isAutomatic, let ahead = blockedAhead {
                decision.waiting[job.id] = .turn(after: ahead)
            } else if let reason = roomReason(job) {
                if let closing = closePaused(for: job, reason, behind: line[(place + 1)...]) {
                    decision.waiting[job.id] = .closing(closing)
                    blockedAhead = blockedAhead ?? job.id
                } else {
                    decision.waiting[job.id] = reason
                    blockedAhead = blockedAhead ?? job.id
                    keepRoom(for: job)
                }
            } else {
                start(job)
            }
        }
        closeSomethingIfStuck(line)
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

        // Go first is for urgent jobs. It may interrupt any of the others, so it also comes before them.
        let first = pick { $0.placement == .first }
        let paused = pick {
            $0.isOnBreak && ![.first, .background, .byHand(.hold)].contains($0.placement)
        }
        let next = pick(by: \.placedAt) { !$0.isOnBreak && $0.placement == .byHand(.next) }.reversed()
        let automatic = waiting(.automatic)
        var line: [JobFacts]
        /// Where a job goes when the one it was placed behind is already rendering or gone.
        var top: Int
        if isAutomatic {
            let guests = automatic.filter { quickHost(for: $0) != nil }
            line = first + guests + paused
            top = line.count
            line += next + automatic.filter { job in !guests.contains { $0.id == job.id } }
            // A paused background job gives way to everyone, so it goes back to its own place.
            line += pick { $0.isOnBreak && $0.placement == .background } + waiting(.background)
        } else {
            line = pick { $0.isOnBreak && $0.placement != .byHand(.hold) }
            top = line.count
            line += next
            line += pick { !$0.isOnBreak && [.first, .automatic, .background].contains($0.placement) }
        }
        line += pick { $0.placement == .byHand(.hold) }

        var behind = pick(by: \.placedAt) { !$0.isOnBreak && $0.target != nil }
        while !behind.isEmpty {
            // One whose target is still to be placed waits. In a loop nobody is ready, so the first one goes on top.
            let ready = behind.firstIndex { job in !behind.contains { $0.id == job.target } } ?? 0
            let job = behind.remove(at: ready)
            if let index = line.firstIndex(where: { $0.id == job.target }) {
                // Behind an urgent job isn't urgent itself, so the current render still comes first.
                let place = max(index + 1, top)
                line.insert(job, at: place)
                if place == top { top += 1 }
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
        if job.placement == .byHand(.hold) { return .onHold }
        let unfinished = job.waitsFor.filter { jobs[$0] != nil || snapshot.standingStill.contains($0) }
        if !unfinished.isEmpty { return .jobs(unfinished.sorted()) }
        if let hold = snapshot.mac.hold { return .mac(hold) }
        if !job.isWithinSetHours { return .setHours }
        if let free = job.freeDisk, free < limits.lowestDiskSpace {
            return .disk(free: free, lowest: limits.lowestDiskSpace)
        }
        if let need = job.memoryNeed, need > mostMemory { return .tooBig(needs: need, most: mostMemory) }
        // Right behind another job means not before it.
        if !job.isOnBreak, let target = job.target, snapshot.standingStill.contains(target) {
            return .turn(after: target)
        }
        if !job.isOnBreak, let target = job.target.flatMap({ jobs[$0] }), !target.isRendering,
            !decision.start.contains(target.id), !isInLoop(job)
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

    func roomReason(_ job: JobFacts) -> WaitReason? {
        if let better, withheld.contains(job.id) { return .roomKeptFor(better) }
        if let unmeasured = rendering.first(where: { $0.memoryNeed == nil }) {
            return .beingMeasured(unmeasured.id)
        }
        if let unmeasured = snapshot.fromBefore.first(where: { $0.memoryNeed == nil }) {
            return .beingMeasured(unmeasured.job)
        }

        let others = keptRoom(besides: job)
        if job.workload == .gpu {
            if graphicsJobs >= limits.graphicsJobs {
                // Programs that Bullpen can't pause fill the limit alone, so pausing one of its jobs would make no room.
                if snapshot.mac.outsideGraphicsJobs >= limits.graphicsJobs { return .outsideRender }
                let running = rendering.first { $0.workload == .gpu }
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
            if let program = snapshot.fromBefore.first { return .mustRunAlone(running: program.job) }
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
        if job.workload == .gpu { graphicsJobs += 1 }
    }

    /// Keeps room for a job that found none.
    ///
    /// The current render, Go first and next in line get it at once, because someone chose them. The first of the
    /// others gets it after it has waited long enough. Room is only kept while a job of ours is running or closing,
    /// and can give it back. Otherwise something outside Bullpen is in the way, and holding everyone up wouldn't help.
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
        guard !kept.contains(where: { $0.id == job.id }) else { return }
        // If it only waits for a graphics render to end, that render's memory comes back with it.
        var returning: Int64 = 0
        if job.workload == .gpu, graphicsJobs >= limits.graphicsJobs {
            returning =
                rendering.filter { $0.workload == .gpu }.map { $0.stillToTake + $0.memoryUsed }.min()
                ?? 0
        }
        keep(job, returning: returning)
    }

    /// Room kept for others. It only counts while a job of ours can give room back.
    func keptRoom(besides job: JobFacts) -> [Kept] {
        guard !rendering.isEmpty || !decision.close.isEmpty || !snapshot.fromBefore.isEmpty else { return [] }
        return kept.filter { $0.id != job.id }
    }

    private mutating func keep(_ job: JobFacts, returning: Int64) {
        kept.append(
            Kept(
                id: job.id, memory: max(0, job.stillToTake - returning),
                graphics: job.workload == .gpu ? 1 : 0,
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
            if hosts.contains(where: { $0.workload == .gpu }) { kept[kept.count - 1].graphics = 0 }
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

    /// Whether a quick job of this length still fits in the share. If the render's program is closed, or has to be,
    /// loading it again counts too.
    func hasShare(_ host: JobFacts, for length: Double, closing: Bool = false) -> Bool {
        let reload = closing || host.phase == .onBreak(loaded: false) ? host.loadingTime : 0
        return host.quickTimeGiven + length + reload <= limits.quickShare
    }

    /// The long render on a break that this quick job can go in for.
    func quickHost(for job: JobFacts) -> JobID? {
        guard !plainQuickJobs.contains(job.id), let length = quickLength(job), standingReason(job) == nil
        else {
            return nil
        }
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
            guard candidates.count == open.count, keptRoom(besides: job).isEmpty else { return nil }
            closing = candidates
        } else {
            let available = memory - keptRoom(besides: job).reduce(0) { $0 + $1.memory }
            for host in candidates where job.stillToTake > available + freed {
                freed += host.memoryUsed
                closing.append(host)
            }
            guard job.stillToTake <= available + freed else { return nil }
            for host in closing where job.stillToTake <= available + freed - host.memoryUsed {
                freed -= host.memoryUsed
                closing.removeAll { $0.id == host.id }
            }
        }
        guard let host = closing.first else { return nil }
        for other in closing { decision.close[other.id] = job.id }
        kept.removeAll { $0.id == job.id }
        keep(job, returning: freed)
        return host.id
    }

    /// Nothing runs and nothing can start, because paused programs hold the memory. Then the first job that closing
    /// some of them would help gets its turn, even if they come before it.
    private mutating func closeSomethingIfStuck(_ line: [JobFacts]) {
        guard rendering.isEmpty, decision.close.isEmpty else { return }
        kept = []
        for job in line where standingReason(job) == nil {
            guard let reason = decision.waiting[job.id],
                let closing = closePaused(for: job, reason, behind: line[...])
            else { continue }
            decision.waiting[job.id] = .closing(closing)
            for id in decision.close.keys where jobs[id].map({ standingReason($0) == nil }) == true {
                decision.waiting[id] = .onBreak(for: job.id)
            }
            return
        }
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

    /// The first job a break could be for, if jobs that start now would be in its way, and those jobs.
    func startsInTheWay() -> (JobID, Set<JobID>)? {
        for id in round.decision.line {
            guard let job = waitingForRoom(id) else { continue }
            // A quick job goes in between frames, so it never keeps a longer one from starting.
            let starts = round.decision.start.compactMap { round.jobs[$0] }.filter {
                (job.placement == .first || $0.placement == .background) && mayInterrupt(job, $0)
            }
            if !starts.isEmpty { return (id, Set(starts.map(\.id))) }
        }
        return nil
    }

    /// The job, if it waits for room that a break could make.
    private func waitingForRoom(_ id: JobID) -> JobFacts? {
        guard let job = round.jobs[id], let reason = round.decision.waiting[id],
            round.standingReason(job) == nil
        else { return nil }
        switch reason {
        case .closing: return nil
        // The room is there, but someone else is next. Only quick jobs may go around that.
        case .roomKeptFor: return round.quickLength(job) == nil ? nil : job
        default: return job
        }
    }

    func planned() -> Scheduler.Decision {
        var decision = round.decision
        if decision.close.isEmpty {
            plan(&decision)
        } else {
            // Programs are closing, so plan once they have. Breaks asked for earlier still stand.
            for host in round.rendering {
                guard case .rendering(let id?) = host.phase, decision.waiting[id] != nil else { continue }
                decision.breaks[host.id] = id
            }
        }
        return decision
    }

    private func plan(_ decision: inout Scheduler.Decision) {
        // What the queue looks like after this round.
        var ahead = snapshot
        for index in ahead.jobs.indices where decision.start.contains(ahead.jobs[index].id) {
            let id = ahead.jobs[index].id
            ahead.jobs[index].phase = .rendering(breakFor: nil)
            ahead.jobs[index].guestOf = decision.guests[id]
        }
        for id in decision.line {
            guard let job = waitingForRoom(id) else { continue }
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
                case .turn(let host)? where pausing.contains(host): decision.waiting[other] = reason
                case .memory?: decision.waiting[other] = reason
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
        // After its first frame the render's memory is known, and the quick job may well fit beside it.
        guard host.placement != .first, host.memoryNeed != nil, let length = round.quickLength(job) else {
            return false
        }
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
    private func started(_ job: JobFacts, pausing: [JobID], in queue: QueueSnapshot) -> QueueSnapshot? {
        var after = queue
        for index in after.jobs.indices where pausing.contains(after.jobs[index].id) {
            // By the end of its frame it holds everything it needs.
            let host = after.jobs[index]
            after.mac.freeMemory -= host.stillToTake
            after.jobs[index].memoryUsed += host.stillToTake
            after.jobs[index].phase = .onBreak(loaded: true)
        }
        let settled = Self.settle(after)
        guard settled.decision.start.contains(job.id) else { return nil }
        let ahead = settled.decision.line.prefix { $0 != job.id }.compactMap { round.jobs[$0] }
        if round.quickLength(job) == nil,
            ahead.contains(where: {
                [.first, .byHand(.next)].contains($0.placement) && round.standingReason($0) == nil
                    && settled.decision.waiting[$0.id] != nil
            })
        {
            // It would only start because stopping everything also lifts the room kept for a job ahead of it.
            return nil
        }
        if let length = round.quickLength(job) {
            // Closing the render for a quick job means loading it again, and that has to fit in the share too.
            for host in settled.snapshot.jobs where pausing.contains(host.id) && host.placement != .background
            {
                guard round.hasShare(host, for: length) else { return nil }
            }
        }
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
        let round = Round.granted(snapshot)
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
        var decision = Round.granted(closed).decision
        decision.start += round.decision.start
        return (decision, closed)
    }
}
