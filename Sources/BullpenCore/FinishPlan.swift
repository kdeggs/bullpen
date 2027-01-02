import Foundation

/// When each job in the queue should be done, if nothing else happens.
///
/// It lets the scheduler run through the queue on a pretend clock, so breaks for quick jobs, memory, places in line and
/// set hours count the way they will. What nobody can foresee has no finish time, and neither has what comes behind it.
public struct FinishPlan: Hashable, Sendable {
    /// What a forecast says about one job.
    public struct Work: Hashable, Sendable {
        /// Seconds left to render, with loading if its program isn't open. Nil if nobody knows.
        public var rest: ClosedRange<Double>?
        /// Seconds one frame takes. Only between two frames can it make room.
        public var frame: Double?
        /// When it got its place, if it is rendering.
        public var began: Date?
        /// Seconds until the frame that is rendering should be done.
        public var untilFrameEnd: Double?
        /// If somebody pauses or stops it, it gives its place away after this frame.
        public var leaves: Leaving?
        /// The part of `rest`, from 0 to 1, that runs in the background once the frames before it are there.
        public var laterPart: Double?

        public enum Leaving: Hashable, Sendable {
            /// It goes on when somebody wants it to, and what waits for it waits until then.
            case pauses
            case ends
        }

        public init(
            rest: ClosedRange<Double>?, frame: Double? = nil, untilFrameEnd: Double? = nil,
            began: Date? = nil,
            leaves: Leaving? = nil, laterPart: Double? = nil
        ) {
            self.rest = rest
            self.frame = frame
            self.untilFrameEnd = untilFrameEnd
            self.began = began
            self.leaves = leaves
            self.laterPart = laterPart
        }
    }

    /// A program that an earlier service started. It takes a place until it ends.
    public struct LeftOver: Hashable, Sendable {
        public var id: JobID
        public var rest: ClosedRange<Double>?
        /// Whether it counts as a GPU job in `MacState.outsideGraphicsJobs`.
        public var usesGPU: Bool
        public init(id: JobID, rest: ClosedRange<Double>?, usesGPU: Bool) {
            self.id = id
            self.rest = rest
            self.usesGPU = usesGPU
        }
    }

    /// The part of the day for long renders.
    public struct Hours: Sendable {
        /// Only renders with more seconds left than this keep to the hours.
        public var longRender: Double
        public var contains: @Sendable (Date) -> Bool
        /// The next time they begin or end.
        public var nextChange: @Sendable (_ after: Date) -> Date
        public init(
            longRender: Double, contains: @escaping @Sendable (Date) -> Bool,
            nextChange: @escaping @Sendable (Date) -> Date
        ) {
            self.longRender = longRender
            self.contains = contains
            self.nextChange = nextChange
        }
    }

    public private(set) var finish: [JobID: ClosedRange<Date>] = [:]

    public init() {}

    /// - Parameter snapshot: How things are at the moment the plan starts.
    public init(
        _ snapshot: QueueSnapshot, _ work: [JobID: Work], leftOver: [LeftOver] = [], hours: Hours? = nil
    ) {
        let soonest = Rehearsal(snapshot, work, leftOver, hours, \.lowerBound).ends
        let latest = Rehearsal(snapshot, work, leftOver, hours, \.upperBound).ends
        for (id, first) in soonest {
            if let last = latest[id] { finish[id] = min(first, last)...max(first, last) }
        }
    }
}

/// One way the queue can go: each job takes its shortest time, or each its longest.
private struct Rehearsal {
    private struct Player {
        var facts: JobFacts
        /// Endless if nobody knows.
        var rest: Double
        let frame: Double
        /// Until it can make room.
        var toFrameEnd: Double
        var began: Date
        let leaves: FinishPlan.Work.Leaving?
        /// With this much left, it moves to the background.
        var movesAt: Double?
        var isTrial = false
        /// Its program closed for a quick job, so loading it again counts as time given to that one.
        var closedForQuickJob = false
    }

    private(set) var ends: [JobID: Date] = [:]
    private var now: Date
    private var mac: MacState
    private let snapshot: QueueSnapshot
    /// Jobs that nobody can say when they go on.
    private var standing: Set<JobID>
    private let hours: FinishPlan.Hours?
    private var players: [JobID: Player] = [:]
    private var leftOver: [(id: JobID, rest: Double, usesGPU: Bool)]
    private var fromBefore: [ProgramFromBefore]
    private var given: [JobID: [(at: Date, seconds: Double)]] = [:]

    /// Far more than any real queue needs. Whatever isn't done by then has no finish time.
    private static let mostSteps = 5000

    init(
        _ snapshot: QueueSnapshot, _ work: [JobID: FinishPlan.Work], _ leftOver: [FinishPlan.LeftOver],
        _ hours: FinishPlan.Hours?, _ side: KeyPath<ClosedRange<Double>, Double>
    ) {
        (now, mac, self.snapshot, self.hours) = (snapshot.now, snapshot.mac, snapshot, hours)
        (standing, fromBefore) = (snapshot.standingStill, snapshot.fromBefore)
        self.leftOver = leftOver.map { ($0.id, $0.rest?[keyPath: side] ?? .infinity, $0.usesGPU) }
        for facts in snapshot.jobs {
            let work = work[facts.id]
            let rest = work?.rest?[keyPath: side] ?? .infinity
            let frame = max(0.1, work?.frame ?? rest)
            players[facts.id] = Player(
                facts: facts, rest: rest, frame: frame,
                toFrameEnd: min(max(0.001, work?.untilFrameEnd ?? frame), rest),
                began: work?.began ?? now, leaves: work?.leaves,
                movesAt: rest.isFinite ? work?.laterPart.map { rest * $0 } : nil)
            if facts.quickTimeGiven > 0 { given[facts.id] = [(now, facts.quickTimeGiven)] }
        }
        for _ in 0..<Self.mostSteps where !players.isEmpty || !self.leftOver.isEmpty {
            // A job that starts or closes can let another one start at the same moment, so this decides until nothing changes.
            for _ in 0..<players.count + 2 { if decide() { break } }
            guard step() else { return }
        }
    }

    // MARK: Deciding

    /// Returns whether nothing is left to decide at this moment.
    private mutating func decide() -> Bool {
        var next = snapshot
        (next.now, next.mac) = (now, mac)
        for id in players.keys {
            let recent = (given[id] ?? []).filter {
                now.timeIntervalSince($0.at) < snapshot.limits.quickWindow
            }
            players[id]!.facts.quickTimeGiven = recent.reduce(0) { $0 + $1.seconds }
            players[id]!.facts.isWithinSetHours = mayRun(players[id]!)
        }
        next.jobs = players.values.map(\.facts)
        (next.standingStill, next.fromBefore) = (standing, fromBefore)
        let decision = Scheduler.decide(next)
        for id in players.keys where players[id]!.facts.isRendering {
            players[id]!.facts.phase = .rendering(breakFor: decision.breaks[id])
        }
        for (id, guest) in decision.close {
            players[id]!.closedForQuickJob = players[guest]?.facts.placement == .automatic
            players[id]!.facts.phase = .onBreak(loaded: false)
            players[id]!.rest += players[id]!.facts.loadingTime
            release(id)
        }
        for id in decision.start { start(id, decision) }
        for id in players.keys {
            players[id]!.facts.frontSince =
                id == decision.front ? players[id]!.facts.frontSince ?? now : nil
        }
        return decision.start.isEmpty && decision.close.isEmpty
    }

    private mutating func start(_ id: JobID, _ decision: Scheduler.Decision) {
        var player = players[id]!
        if player.closedForQuickJob, player.facts.phase == .onBreak(loaded: false) {
            given[id, default: []].append((now, player.facts.loadingTime))
        }
        let isNew = player.facts.phase == .waiting
        let loading = player.facts.phase == .onBreak(loaded: true) ? 0 : player.facts.loadingTime
        player.closedForQuickJob = false
        player.facts.guestOf = decision.guests[id]
        player.isTrial = decision.trials.contains(id)
        if isNew { player.began = now }
        player.toFrameEnd = min(player.rest, player.frame + loading)
        // Nobody knows how long a trial frame takes. The plan counts with the time after which it is stopped.
        if player.isTrial { player.toFrameEnd = snapshot.limits.quickJob }
        player.facts.phase = .rendering(breakFor: nil)
        // One that was never measured is taken for one that leaves no room beside it.
        let need = player.facts.memoryNeed ?? max(0, mac.freeMemory - snapshot.limits.memoryToKeepFree)
        mac.freeMemory -= max(0, need - player.facts.memoryUsed)
        player.facts.memoryUsed = max(need, player.facts.memoryUsed)
        players[id] = player
    }

    private mutating func release(_ id: JobID) {
        mac.freeMemory += players[id]!.facts.memoryUsed
        players[id]!.facts.memoryUsed = 0
    }

    private func mayRun(_ player: Player) -> Bool {
        guard let hours, player.rest > hours.longRender else { return true }
        return hours.contains(now)
    }

    /// If the limit is lower than what is rendering, the ones that began last make room.
    private var overLimit: Set<JobID> {
        let rendering = players.values.filter { $0.facts.isRendering && $0.facts.workload == .gpu }
        guard rendering.count > snapshot.limits.graphicsJobs else { return [] }
        let able = rendering.filter(\.facts.canBreak).sorted {
            ($0.began, $0.facts.id) < ($1.began, $1.facts.id)
        }
        let places = max(0, snapshot.limits.graphicsJobs - (rendering.count - able.count))
        return Set(able.dropFirst(places).map(\.facts.id))
    }

    // MARK: Time

    /// Goes to the next moment that can change a decision. Returns whether there is one.
    private mutating func step() -> Bool {
        let overLimit = overLimit
        func mustPause(_ player: Player) -> Bool {
            if case .rendering(.some) = player.facts.phase { return true }
            return player.leaves != nil || player.isTrial || !player.facts.isWithinSetHours
                || overLimit.contains(player.facts.id)
        }
        var delta = Double.infinity
        let running = players.values.filter(\.facts.isRendering)
        for player in running {
            delta = min(delta, mustPause(player) ? player.toFrameEnd : player.rest)
            // Before the first frame is done, nobody else gets in.
            if player.facts.memoryNeed == nil { delta = min(delta, player.toFrameEnd) }
            // From here on it isn't worth a break any more, or doesn't keep to the hours.
            for border in [snapshot.limits.quickJob, hours?.longRender ?? 0]
            where player.rest > border + 0.001 {
                delta = min(delta, player.rest - border)
            }
        }
        for player in running {
            if let border = player.movesAt, player.rest > border { delta = min(delta, player.rest - border) }
        }
        for one in leftOver { delta = min(delta, one.rest) }
        guard delta.isFinite || hours != nil && players.values.contains(where: { !$0.facts.isWithinSetHours })
        else { return false }
        if let hours, players.values.contains(where: { $0.rest > hours.longRender && $0.rest.isFinite }) {
            delta = min(delta, hours.nextChange(now).timeIntervalSince(now))
        }
        if let front = players.values.compactMap(\.facts.frontSince).first {
            let left = snapshot.limits.frontPatience - now.timeIntervalSince(front)
            if left > 0 { delta = min(delta, left) }
        }
        for one in given.values.joined() {
            let left = snapshot.limits.quickWindow - now.timeIntervalSince(one.at)
            if left > 0 { delta = min(delta, left) }
        }
        guard delta.isFinite else { return false }
        delta = max(delta, 0.001)
        now += delta

        for host in Set(running.compactMap(\.facts.guestOf)) where players[host]?.facts.isOnBreak == true {
            given[host, default: []].append((now, delta))
        }
        for one in leftOver where one.rest <= delta {
            ends[one.id] = now
            standing.remove(one.id)
            if one.usesGPU { mac.outsideGraphicsJobs -= 1 }
            for program in fromBefore where program.job == one.id { mac.freeMemory += program.memoryUsed }
            fromBefore.removeAll { $0.job == one.id }
        }
        leftOver = leftOver.filter { $0.rest > delta }.map { ($0.id, $0.rest - delta, $0.usesGPU) }
        for player in running { advance(player, by: delta, mustPause: mustPause(player)) }
        return true
    }

    private mutating func advance(_ player: Player, by delta: Double, mustPause: Bool) {
        let id = player.facts.id
        var player = player
        player.rest -= delta
        player.toFrameEnd -= delta
        guard player.rest > 0.0005 else {
            release(id)
            players[id] = nil
            if player.leaves == nil { ends[id] = now }
            return
        }
        if let border = player.movesAt, player.rest <= border + 0.0005 {
            (player.movesAt, player.facts.placement, player.facts.placedAt) = (nil, .background, now)
        }
        let isFrameDone = player.toFrameEnd <= 0.0005
        while player.toFrameEnd <= 0.0005 { player.toFrameEnd += player.frame }
        player.facts.forecast = player.rest.isFinite ? .seconds(player.rest) : player.facts.forecast
        if isFrameDone { player.facts.memoryNeed = player.facts.memoryNeed ?? player.facts.memoryUsed }
        guard isFrameDone, mustPause else {
            players[id] = player
            return
        }
        let wasTrial = player.isTrial
        (player.isTrial, player.facts.guestOf) = (false, nil)
        player.facts.phase = wasTrial ? .waiting : .onBreak(loaded: true)
        // In the real queue the trial has measured the job by now. The plan can't know the result.
        if wasTrial { player.facts.forecast = .unknown }
        players[id] = player
        if wasTrial || player.leaves != nil { release(id) }
        if let leaves = player.leaves {
            players[id] = nil
            if leaves == .pauses { standing.insert(id) }
        }
    }
}
