import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import Synchronization

/// Runs the queue: asks the scheduler who may start, and carries out what it says.
///
/// Every start goes through `decide`, one at a time. That is what keeps two jobs from getting the last place.
///
/// Each job with a program has one task, `drive`, and nothing else touches that program. Everyone else leaves a wish:
/// what people want is in the `Store`, what the scheduler wants is in `Active`, and the task carries it out when the
/// program is ready for it. A job counts as running until its program is really gone, whatever its record says.
public actor Engine {
    /// Gets a job ready to run. It doesn't start anything yet.
    public typealias Stage = @Sendable (JobRecord) async throws -> any Performance

    /// A job that has a task, and may have a program.
    private struct Active {
        var performance: (any Performance)?
        let program = LastProgram()
        let began: Date
        /// What the scheduler wants: rendering, or standing still for another job.
        var mustRender = true
        /// The scheduler wants the memory of its program, which stands still.
        var mustClose = false
        /// It gives its place back, because a person wants that or its trial frame is done.
        var mustLeave = false
        /// It can't change its mind any more, because its program is closing.
        var isLeaving = false
        /// Whether its program still holds memory while it stands still.
        var isLoaded = false
        var breakFor: JobID?
        var guestOf: JobID?
        /// It may render one frame, to learn how long the job takes.
        var isTrial = false
        var framesStarted = 0
        /// Its script ended, and only its task still has to find out.
        var isOver = false
        var pausedSince: Date?
        /// What its program holds right now.
        var memory: Int64 = 0
        var folder: String?
    }

    /// A program that an earlier service started. It belongs to nobody now, and still uses the Mac.
    private struct LeftOver {
        var program: ProcessIdentity
        var workload: Workload
        var isTurn: Bool
        /// A whole command was running. Nobody can say any more whether it did all of its work.
        var isUncertain: Bool
    }

    private let store: Store
    private let mac: any MacReader
    private let stage: Stage
    private let clock: @Sendable () -> Date
    private let stopLeftOver: @Sendable (ProcessIdentity) async -> Void
    public private(set) var limits: Limits
    public private(set) var order: LineOrder

    private var active: [JobID: Active] = [:]
    /// Tasks of jobs that stand still, until there is something to do.
    private var asleep: [JobID: CheckedContinuation<Void, Never>] = [:]
    /// How jobs ended that couldn't be written down yet.
    private var ended: [JobID: JobRun.Outcome] = [:]
    private var leftOver: [JobID: LeftOver] = [:]
    /// Scripts that asked for a turn, until they end.
    private var turns: [JobID: (run: TurnRun, caller: ProcessIdentity?)] = [:]
    /// Jobs that wait for something outside Bullpen, why, and when to look again.
    private var blocked: [JobID: (reason: String, until: Date)] = [:]
    private var reasons: [JobID: WaitReason] = [:]
    private var line: [JobID] = []
    private var frontSince: [JobID: Date] = [:]
    /// The times each long render stood still for quick jobs.
    private var given: [JobID: [ClosedRange<Date>]] = [:]
    /// Counts programs that went away.
    private var changes = 0
    private var isDeciding = false
    private var mustDecideAgain = false

    /// - Parameter stopLeftOver: Ends a program that an earlier service started.
    public init(
        store: Store, mac: any MacReader = ThisMac(), limits: Limits = Limits(),
        order: LineOrder = .automatic, clock: @escaping @Sendable () -> Date = { Date() },
        stopLeftOver: @escaping @Sendable (ProcessIdentity) async -> Void = {
            await LeftOverProgram.stop($0)
        },
        stage: @escaping Stage
    ) throws {
        self.store = store
        self.mac = mac
        self.limits = limits
        self.order = order
        self.clock = clock
        self.stopLeftOver = stopLeftOver
        self.stage = stage
        for job in try store.withPrograms() {
            guard let program = job.findings.program else { continue }
            leftOver[job.id] = LeftOver(
                program: program, workload: job.request.workload, isTurn: job.request.isTurn,
                isUncertain: job.state == .rendering && job.isWhole)
            // It was being stopped when the service went away.
            if job.state == .cancelled, !job.request.isTurn { Task { await stopLeftOver(program) } }
        }
        for job in try store.queue() {
            try store.change(job.id) {
                $0 = $0.afterRestart
                // Its caller was connected to the earlier service, and is gone with it.
                if $0.request.isTurn {
                    $0.state = .cancelled
                    $0.endedAt = clock()
                }
            }
        }
    }

    // MARK: Deciding

    /// Looks at the queue and the Mac, and does what the scheduler says. Call it whenever something changed, and now and
    /// then while there is anything in the queue.
    public func decide() async {
        // Only one decision at a time. Anything that changes meanwhile leads to another one right after.
        mustDecideAgain = true
        guard !isDeciding else { return }
        isDeciding = true
        defer { isDeciding = false }
        var rereads = 0
        while mustDecideAgain {
            mustDecideAgain = false
            let programs = Set(active.values.compactMap(\.program.identity))
            let before = Set(leftOver.values.map(\.program))
            let changesBefore = changes
            guard let reading = await mac.read(ours: programs, leftOver: before) else { return }
            if changes != changesBefore, rereads < 5 {
                // A program closed meanwhile, so this is no longer how the Mac looks.
                rereads += 1
                mustDecideAgain = true
                continue
            }
            rereads = 0
            // Nothing waits in there, so the queue can't change halfway.
            decide(reading, askedAbout: before)
        }
    }

    private func decideSoon() { Task { await decide() } }

    private func decide(_ reading: MacReading, askedAbout before: Set<ProcessIdentity>) {
        writeDownEnds()
        letGo(reading, askedAbout: before)
        measure(reading)
        let now = clock()
        guard var jobs = try? store.queue() else { return }
        let queued = Set(jobs.map(\.id))
        // A cancelled job isn't in the queue any more. It still counts until its program is gone.
        jobs += active.keys.filter { !queued.contains($0) }.compactMap { try? store.job($0) }
        for job in jobs { active[job.id]?.folder = job.request.folder ?? job.findings.folder }
        let facts = jobs.compactMap { facts(for: $0, now: now) }
        let stray = leftOver.values.count { $0.workload == .gpu }
        let decision = Scheduler.decide(
            QueueSnapshot(
                now: now,
                mac: MacState(
                    totalMemory: reading.totalMemory, freeMemory: reading.freeMemory,
                    outsideGraphicsJobs: reading.outsideGPUJobs.count + stray, hold: reading.hold),
                limits: limits, order: order, jobs: facts,
                standingStill: queued.subtracting(facts.map(\.id))))

        reasons = decision.waiting
        line = decision.line
        frontSince = decision.front.map { [$0: frontSince[$0] ?? now] } ?? [:]
        given = given.filter { queued.contains($0.key) }
        for id in active.keys where active[id]!.mustRender { active[id]!.breakFor = decision.breaks[id] }
        for id in decision.close.keys {
            active[id]?.mustClose = true
            wake(id)
        }
        for id in decision.start {
            guard let job = jobs.first(where: { $0.id == id }) else { continue }
            start(job, guestOf: decision.guests[id], isTrial: decision.trials.contains(id), now: now)
        }
    }

    /// Forgets the left-over programs that are gone.
    private func letGo(_ reading: MacReading, askedAbout before: Set<ProcessIdentity>) {
        for (id, left) in leftOver
        where before.contains(left.program) && !reading.stillRunning.contains(left.program) {
            let isFromBefore = left.program.session != ProcessIdentity.thisSession
            do {
                try store.change(id) {
                    if $0.findings.program == left.program { $0.findings.program = nil }
                    // Running it again could write over what it made. After a restart of the Mac it was surely cut off.
                    guard left.isUncertain, !isFromBefore, $0.state == .waiting else { return }
                    $0.state = .paused
                    $0.reason =
                        "Bullpen restarted while this was running, and can't tell whether it finished. "
                        + "Resume runs it again from the start"
                }
                leftOver[id] = nil
            } catch {
                // Tried again with the next decision.
            }
        }
    }

    /// Notes how much memory each job holds, and remembers the most once it has rendered a frame.
    private func measure(_ reading: MacReading) {
        for (id, job) in active {
            // Between two programs it holds nothing, and will need all of it again.
            let memory = job.program.identity.flatMap { reading.memory[$0] } ?? 0
            active[id]!.memory = memory
            let hasRendered = (try? store.frames(of: id).contains { $0.state == .done }) ?? false
            guard let record = try? store.job(id), memory > record.findings.memoryBytes ?? 0,
                // Anything that can't be split into frames is measured as a whole, while it runs.
                hasRendered || record.request.isTurn || record.isWhole
            else { continue }
            _ = try? store.change(id) { $0.findings.memoryBytes = memory }
        }
    }

    /// `nil` for a job that can neither run nor start now.
    private func facts(for job: JobRecord, now: Date) -> JobFacts? {
        let running = active[job.id]
        if running == nil {
            guard job.state == .waiting, leftOver[job.id] == nil, ended[job.id] == nil else { return nil }
            if let wait = blocked[job.id], wait.until > now { return nil }
        }
        let phase: JobFacts.Phase =
            switch running {
            case nil: .waiting
            // Until its program is gone, it takes its place.
            case let running? where running.mustRender || running.mustLeave:
                .rendering(breakFor: running.mustLeave ? nil : running.breakFor)
            case let running?: .onBreak(loaded: running.isLoaded)
            }
        let since = now.addingTimeInterval(-limits.quickWindow)
        let standing = running?.pausedSince.map { [$0...max($0, now)] } ?? []
        let quickTime = ((given[job.id] ?? []) + standing).reduce(0) { total, time in
            total + max(0, time.upperBound.timeIntervalSince(max(time.lowerBound, since)))
        }
        return JobFacts(
            id: job.id, phase: phase, workload: job.request.workload, placement: job.placement,
            placedAt: job.placedAt, waitingSince: job.addedAt, frontSince: frontSince[job.id],
            memoryNeed: job.findings.memoryBytes ?? job.request.memoryBytes, memoryUsed: running?.memory ?? 0,
            forecast: forecast(job, isOpen: running != nil), loadingTime: job.findings.loadingSeconds ?? 0,
            canBreak: job.request.allowPauses && !job.isWhole && running?.mustLeave != true,
            quickTimeGiven: quickTime, guestOf: running?.guestOf, waitsFor: Set(job.request.waitsFor),
            freeDisk: freeSpace(job.request.folder ?? job.findings.folder))
    }

    private func freeSpace(_ folder: String?) -> Int64? { folder.flatMap(mac.freeSpace) }

    private func forecast(_ job: JobRecord, isOpen: Bool) -> Forecast {
        let known = (try? store.frames(of: job.id)) ?? []
        let times = known.sorted { $0.at < $1.at }.compactMap(\.seconds).suffix(10)
        let left = job.frames.map { $0.subtracting(FrameSet(known.map(\.frame))).count }
        let loading = isOpen ? 0 : job.findings.loadingSeconds ?? 0
        if let left, !times.isEmpty {
            let average = times.reduce(0, +) / Double(times.count)
            return .seconds(Double(left) * average + loading)
        }
        if let expected = job.request.expectedSeconds { return .seconds(expected) }
        if let atLeast = job.findings.frameTakesMoreThan {
            // Longer than this, so never as short as it.
            return .seconds(Double(max(1, left ?? 1)) * atLeast + 1)
        }
        return job.canSplit ? .needsTrial : .unknown
    }

    // MARK: Starting

    private func start(_ job: JobRecord, guestOf host: JobID?, isTrial: Bool, now: Date) {
        let id = job.id
        if let paused = active[id] {
            guard !paused.mustLeave else { return }
            if let since = paused.pausedSince { given[id, default: []].append(since...max(since, now)) }
            active[id]!.mustRender = true
            active[id]!.breakFor = nil
            active[id]!.pausedSince = nil
            active[id]!.guestOf = nil
            wake(id)
            return
        }
        // On record first. If that isn't possible, it doesn't start, and the next decision tries again.
        let started = try? store.change(id) {
            guard $0.state == .waiting else { return }
            $0.state = .rendering
            $0.startedAt = $0.startedAt ?? now
            $0.reason = nil
            if $0.request.isTurn { $0.findings.program = turns[id]?.caller }
        }
        guard let started, started.state == .rendering else { return }
        blocked[id] = nil
        var one = Active(began: now)
        one.guestOf = host
        one.isTrial = isTrial
        one.folder = job.request.folder ?? job.findings.folder
        if job.request.isTurn { one.program.identity = turns[id]?.caller }
        active[id] = one
        Task { await drive(started) }
        if isTrial { stopTrial(of: id, began: one.program, after: limits.quickJob) }
    }

    /// A trial frame that takes too long says enough: the job isn't quick.
    private func stopTrial(of id: JobID, began program: LastProgram, after seconds: Double) {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard let job = active[id], job.program === program, !job.isLeaving else { return }
            _ = try? store.change(id) { $0.findings.frameTakesMoreThan = seconds }
            leaveNow(id)
        }
    }

    // MARK: The one task of a job

    /// Everything that happens to the program of a job, one step after the other.
    private func drive(_ job: JobRecord) async {
        let id = job.id
        var outcome = JobRun.Outcome.paused
        do {
            let performance = try await performance(for: job)
            active[id]!.performance = performance
            outcome = await drive(job, performance)
            active[id]!.isLeaving = true
            if active[id]!.isOver, outcome == .paused {
                // The script ended while it was on its way out. Its run says how.
                outcome = await performance.run(willRun: { _ in }, shouldPause: { true })
            }
            await performance.close()
        } catch let failure as ChildProcess.LaunchFailure {
            outcome = failure.mayPass ? .blocked(failure.sentence) : .failed(failure.sentence)
        } catch {
            outcome = .failed("\(error)")
        }
        active[id] = nil
        changes += 1
        // From here on, nothing of it runs any more.
        ended[id] = outcome
        writeDownEnds()
        await decide()
    }

    /// Returns when the job gives its place back.
    private func drive(_ job: JobRecord, _ performance: any Performance) async -> JobRun.Outcome {
        let id = job.id
        let willRun = willRun(id)
        while !active[id]!.mustLeave {
            if active[id]!.mustClose {
                await performance.close()
                changes += 1
                active[id]!.mustClose = false
                active[id]!.isLoaded = false
                // A reading from before the close must not count it again.
                active[id]!.program.identity = nil
                active[id]!.memory = 0
                // Its memory is free now, so someone may start.
                decideSoon()
            } else if active[id]!.mustRender {
                let outcome = await performance.run(willRun: willRun) { await self.shouldPause(id) }
                guard outcome == .paused, !active[id]!.isTrial else { return outcome }
                let isLoaded = await performance.isLoaded
                if active[id]!.isOver { continue }
                active[id]!.isLoaded = isLoaded
                if !isLoaded, !job.request.isTurn {
                    changes += 1
                    active[id]!.program.identity = nil
                    active[id]!.memory = 0
                }
                active[id]!.mustRender = false
                active[id]!.breakFor = nil
                active[id]!.pausedSince = clock()
                decideSoon()
            } else {
                await withCheckedContinuation { asleep[id] = $0 }
            }
        }
        return .paused
    }

    private func wake(_ id: JobID) { asleep.removeValue(forKey: id)?.resume() }

    /// Stops a job in the middle of a frame.
    private func leaveNow(_ id: JobID) {
        guard let job = active[id] else { return }
        active[id]!.mustLeave = true
        active[id]!.isLeaving = true
        // Its own task waits for the program, and this only cuts that short.
        if let performance = job.performance { Task { await performance.interrupt() } }
        wake(id)
    }

    private func performance(for job: JobRecord) async throws -> any Performance {
        guard job.request.isTurn else { return try await stage(job) }
        // A turn was made when its caller asked for it.
        guard let turn = turns[job.id] else { throw CallerGone() }
        return turn.run
    }

    /// Puts each program on record before it runs, so a restart always knows to look for it.
    private func willRun(_ id: JobID) -> ChildProcess.WillRun {
        let last = active[id]!.program
        return { [store] pid in
            guard let identity = ProcessTable.identity(of: pid) else { throw NotFound() }
            guard try store.change(id, { $0.findings.program = identity }) != nil else { throw NotFound() }
            last.identity = identity
        }
    }

    /// Asked by a job between two frames.
    private func shouldPause(_ id: JobID) -> Bool {
        guard let job = active[id], !job.mustLeave else { return true }
        if job.breakFor != nil || (job.isTrial && job.framesStarted > 0) { return true }
        // The scheduler lets it go on once there is room again.
        if let free = freeSpace(job.folder), free < limits.lowestDiskSpace { return true }
        active[id]!.framesStarted += 1
        return false
    }

    // MARK: Ending

    /// Writes down how jobs ended. What can't be written stays here, and the next decision tries again.
    private func writeDownEnds() {
        for (id, outcome) in ended {
            let now = clock()
            do {
                let job = try store.change(id) { Self.end(&$0, with: outcome, at: now) }
                ended[id] = nil
                if case .blocked(let reason) = outcome, job?.state == .waiting {
                    blocked[id] = (reason, now.addingTimeInterval(30))
                }
                if job?.state.hasEnded ?? true { turns[id] = nil }
            } catch { continue }
        }
    }

    /// The record may say more than the outcome, because people changed their minds while the program was closing.
    private static func end(_ job: inout JobRecord, with outcome: JobRun.Outcome, at now: Date) {
        job.findings.program = nil
        guard !job.state.hasEnded else { return }
        switch outcome {
        case .finished:
            job.state = .finished
            job.endedAt = now
            job.reason = nil
        case .failed(let reason):
            job.state = .failed
            job.endedAt = now
            job.reason = reason
        case .needsApproval where job.state == .rendering:
            job.state = job.isApproved ? .waiting : .needsApproval
        case .inTheWay(let reason) where job.state == .rendering:
            job.state = .paused
            job.reason = reason
        case _ where job.state == .rendering: job.state = .waiting
        default: break
        }
    }

    // MARK: Changes by people and agents

    /// Why something a person asked for can't be done.
    public struct Refusal: Error, Hashable, Sendable, CustomStringConvertible {
        public var description: String
    }

    public func add(_ request: JobRecord.Request, placement: Placement = .automatic) async throws -> JobRecord
    {
        let job = try store.add(request, placement: placement, at: clock())
        await decide()
        return try store.job(job.id) ?? job
    }

    /// Puts a script's turn in line. The caller waits for `itsTurn`, and calls `endTurn` once the script has ended.
    ///
    /// - Parameter caller: The program that asked. The script is one of its children.
    public func turn(
        _ request: JobRecord.Request, placement: Placement = .automatic, caller: ProcessIdentity?
    ) async throws -> (JobID, TurnRun) {
        let job = try store.add(request, placement: placement, at: clock())
        let turn = TurnRun()
        turns[job.id] = (turn, caller)
        await decide()
        return (job.id, turn)
    }

    public func endTurn(_ id: JobID, _ outcome: JobRun.Outcome) async {
        guard let turn = turns[id] else { return }
        active[id]?.isOver = true
        await turn.run.end(outcome)
        if active[id] == nil {
            // Without a task there is nobody else to write it down.
            ended[id] = outcome
        } else {
            // If it stood still at a checkpoint, its task still has to find out.
            active[id]!.mustRender = true
            wake(id)
        }
        await decide()
    }

    /// Pauses a job after the frame it is on.
    public func pause(_ id: JobID) async throws {
        if let running = active[id], running.mustRender, let job = try store.job(id), job.isWhole {
            throw Refusal(
                description:
                    "\(job.request.name) can't pause, because it runs as one piece. It can be cancelled")
        }
        try store.change(id) { if !$0.state.hasEnded { $0.state = .paused } }
        active[id]?.mustLeave = true
        wake(id)
        await decide()
    }

    /// Puts a job that was paused, held, failed or cancelled back in line. Finished frames stay finished.
    public func resume(_ id: JobID) async throws {
        let failed = try store.frames(of: id).filter { $0.state == .failed }.map(\.frame)
        try store.forget(failed, of: id)
        // Between frames it can go straight on. If its program is closing already, it gets back in line.
        let goesOn = active[id].map { !$0.isLeaving } ?? false
        let job = try store.change(id) {
            if $0.placement == .byHand(.hold) { $0.placement = .automatic }
            guard $0.state != .finished, $0.state != .rendering, $0.state != .needsApproval else { return }
            $0.state = goesOn ? .rendering : .waiting
            $0.endedAt = nil
            $0.reason = nil
        }
        if goesOn, job?.state == .rendering, active[id]?.isTrial == false { active[id]!.mustLeave = false }
        blocked[id] = nil
        await decide()
    }

    public func cancel(_ id: JobID) async throws {
        let now = clock()
        let job = try store.change(id) {
            guard !$0.state.hasEnded else { return }
            $0.state = .cancelled
            $0.endedAt = now
        }
        guard job?.state == .cancelled else { return }
        active[id]?.mustLeave = true
        if let turn = turns[id] {
            // Before its task closes it, so that the task waits until the script has stopped.
            await turn.run.interrupt()
            if active[id] == nil { turns[id] = nil }
        }
        leaveNow(id)
        if let left = leftOver[id], !left.isTurn {
            Task {
                await stopLeftOver(left.program)
                await decide()
            }
        }
        await decide()
    }

    public func approve(_ id: JobID) async throws {
        try store.change(id) {
            $0.isApproved = true
            if $0.state == .needsApproval { $0.state = .waiting }
        }
        await decide()
    }

    public func place(_ id: JobID, _ placement: Placement) async throws {
        let now = clock()
        try store.change(id) {
            $0.placement = placement
            $0.placedAt = now
        }
        await decide()
    }

    public func set(_ limits: Limits, order: LineOrder) async {
        self.limits = limits
        self.order = order
        await decide()
    }

    // MARK: Telling

    /// Whether anything needs the Mac to be looked at now and then.
    public var isBusy: Bool {
        !active.isEmpty || !ended.isEmpty || !leftOver.isEmpty || !((try? store.queue()) ?? []).isEmpty
    }

    public func state(of job: JobRecord) -> (state: JobReport.State, reason: String?) {
        if let running = active[job.id], !job.state.hasEnded {
            if job.state == .paused { return (.rendering, "Pausing after this frame") }
            return running.mustRender ? (.rendering, nil) : (.pausedForJob, sentence(job.id))
        }
        switch job.state {
        case .finished: return (.finished, nil)
        case .failed: return (.failed, job.reason)
        case .cancelled: return (.cancelled, nil)
        case .needsApproval: return (.needsApproval, "The test frames are ready")
        case .paused: return (.paused, job.reason)
        case .waiting, .rendering: break
        }
        if let wait = blocked[job.id] { return (.paused, wait.reason) }
        if let left = leftOver[job.id] {
            return (
                .waiting,
                left.isUncertain
                    ? "Bullpen restarted. The command it started before is still running"
                    : "Waiting for its earlier program to finish its frame"
            )
        }
        return (job.placement == .byHand(.hold) ? .held : .waiting, sentence(job.id))
    }

    private func sentence(_ id: JobID) -> String? {
        reasons[id]?.sentence { other in
            (try? store.job(other))?.request.name ?? "job \(other)"
        }
    }

    public func line(of id: JobID) -> Int? { line.firstIndex(of: id) }
    public func current(_ id: JobID) -> JobRun.Current? { active[id]?.performance?.current }
}

/// The program a job started last. The job writes it down from wherever it is, and the queue reads it.
private final class LastProgram: Sendable {
    private let last = Mutex<ProcessIdentity?>(nil)
    var identity: ProcessIdentity? {
        get { last.withLock { $0 } }
        set { last.withLock { $0 = newValue } }
    }
}

private struct CallerGone: Error, CustomStringConvertible {
    var description: String { "The terminal that asked for this turn was closed" }
}

private struct NotFound: Error, CustomStringConvertible {
    var description: String { "macOS didn't say anything about the program that just started" }
}

extension JobRecord {
    /// The frames of the whole job, as far as anyone knows yet.
    var frames: FrameSet? { request.frames ?? findings.scene?.frames }
    /// Whether one frame can be rendered by itself.
    var canSplit: Bool {
        !request.isTurn && (request.frameCommand != nil || BlenderCommand.isBlender(request.command))
    }
    /// A command that runs from start to end in one piece.
    var isWhole: Bool { !request.isTurn && !canSplit }
}
