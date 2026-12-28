import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation

/// Runs the queue: asks the scheduler who may start, and carries out what it says.
///
/// Every start goes through `decide`, one at a time. That is what keeps two jobs from getting the last place.
public actor Engine {
    /// Gets a job ready to run. It doesn't start anything yet.
    public typealias Stage = @Sendable (JobRecord) async throws -> any Performance

    /// A job that has a program, or is about to.
    private struct Active {
        var performance: (any Performance)?
        var isRendering = true
        /// Whether its program still holds memory while it stands still.
        var isLoaded = false
        var breakFor: JobID?
        var guestOf: JobID?
        /// It may render one frame, to learn how long the job takes.
        var isTrial = false
        /// A person wants it to stop after the current frame.
        var isStopping = false
        var framesStarted = 0
        var began: Date
        var pausedSince: Date?
        var group: pid_t?
        var memory: Int64 = 0
    }

    private let store: Store
    private let mac: any MacReader
    private let stage: Stage
    private let clock: @Sendable () -> Date
    public private(set) var limits: Limits
    public private(set) var order: LineOrder

    private var active: [JobID: Active] = [:]
    private var reasons: [JobID: WaitReason] = [:]
    private var line: [JobID] = []
    private var frontSince: [JobID: Date] = [:]
    /// The times each long render stood still for quick jobs.
    private var given: [JobID: [ClosedRange<Date>]] = [:]
    /// Jobs that wait for something outside Bullpen, why, and when to look again.
    private var blocked: [JobID: (reason: String, until: Date)] = [:]
    /// Programs that an earlier service started and that may still be running.
    private var leftOver: [JobID: ProcessIdentity] = [:]
    /// Scripts that asked for a turn, until their job ends.
    private var turns: [JobID: TurnRun] = [:]
    private var isDeciding = false
    private var mustDecideAgain = false

    public init(
        store: Store, mac: any MacReader = ThisMac(), limits: Limits = Limits(),
        order: LineOrder = .automatic,
        clock: @escaping @Sendable () -> Date = { Date() }, stage: @escaping Stage
    ) throws {
        self.store = store
        self.mac = mac
        self.limits = limits
        self.order = order
        self.clock = clock
        self.stage = stage
        for job in try store.queue() {
            if let program = job.findings.program, job.state == .rendering { leftOver[job.id] = program }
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
    /// then while jobs wait.
    public func decide() async {
        // Only one decision at a time. Anything that changes meanwhile leads to another one right after.
        mustDecideAgain = true
        guard !isDeciding else { return }
        isDeciding = true
        defer { isDeciding = false }
        while mustDecideAgain {
            mustDecideAgain = false
            await decideOnce()
        }
    }

    private func decideOnce() async {
        for (id, job) in active { active[id]?.group = await job.performance?.group }
        let groups = active.values.compactMap(\.group)
        guard let reading = await mac.read(ours: groups, lookingFor: Set(leftOver.values)) else { return }
        // From here to the end of the changes nothing waits, so the queue can't change underneath.
        leftOver = leftOver.filter { reading.stillRunning.contains($0.value) }
        measure(reading)
        let now = clock()
        guard let jobs = try? store.queue() else { return }
        let known = Set(jobs.map(\.id))
        let facts = jobs.compactMap { facts(for: $0, now: now) }
        let stray = jobs.filter { leftOver[$0.id] != nil && $0.request.workload == .gpu }.count
        let decision = Scheduler.decide(
            QueueSnapshot(
                now: now,
                mac: MacState(
                    totalMemory: reading.totalMemory, freeMemory: reading.freeMemory,
                    outsideGraphicsJobs: reading.outsideGPUJobs.count + stray, hold: reading.hold),
                limits: limits, order: order, jobs: facts))

        reasons = decision.waiting
        line = decision.line
        frontSince = decision.front.map { [$0: frontSince[$0] ?? now] } ?? [:]
        given = given.filter { known.contains($0.key) }
        for id in active.keys where active[id]!.isRendering { active[id]!.breakFor = decision.breaks[id] }
        for id in decision.start {
            guard let job = jobs.first(where: { $0.id == id }) else { continue }
            start(job, guestOf: decision.guests[id], isTrial: decision.trials.contains(id), now: now)
        }

        for id in decision.close.keys {
            active[id]?.isLoaded = false
            await active[id]?.performance?.close()
        }
        // The memory of a closed program is free now, so someone may start.
        if !decision.close.isEmpty { mustDecideAgain = true }
    }

    /// Remembers how much memory each job takes, once it has rendered a frame.
    private func measure(_ reading: MacReading) {
        for (id, job) in active {
            guard let group = job.group, let memory = reading.memory[group] else { continue }
            active[id]!.memory = max(job.isRendering ? job.memory : 0, memory)
            let hasRendered = (try? store.frames(of: id).contains { $0.state == .done }) ?? false
            let peak = active[id]!.memory
            _ = try? store.change(id) { record in
                if record.findings.program != reading.leaders[group] {
                    record.findings.program = reading.leaders[group]
                }
                // Anything that can't be split into frames is measured as a whole, while it runs.
                if hasRendered || record.request.isTurn || record.frames == nil {
                    record.findings.memoryBytes = max(record.findings.memoryBytes ?? 0, peak)
                }
            }
        }
    }

    private func facts(for job: JobRecord, now: Date) -> JobFacts? {
        let running = active[job.id]
        if running == nil {
            guard job.state == .waiting, leftOver[job.id] == nil else { return nil }
            if let wait = blocked[job.id], wait.until > now { return nil }
        }
        let phase: JobFacts.Phase =
            switch running {
            case nil: .waiting
            case let running? where running.isRendering: .rendering(breakFor: running.breakFor)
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
            canBreak: job.request.allowPauses && (job.frames != nil || job.request.isTurn),
            quickTimeGiven: quickTime, guestOf: running?.guestOf, waitsFor: Set(job.request.waitsFor))
    }

    private func forecast(_ job: JobRecord, isOpen: Bool) -> Forecast {
        let done = (try? store.frames(of: job.id)) ?? []
        let times = done.sorted { $0.at < $1.at }.suffix(10).compactMap(\.seconds)
        if let frames = job.frames, !times.isEmpty {
            let left = frames.subtracting(FrameSet(done.map(\.frame))).count
            let average = times.reduce(0, +) / Double(times.count)
            return .seconds(Double(left) * average + (isOpen ? 0 : job.findings.loadingSeconds ?? 0))
        }
        if let expected = job.request.expectedSeconds { return .seconds(expected) }
        return job.canSplit ? .needsTrial : .unknown
    }

    // MARK: Starting and ending

    private func start(_ job: JobRecord, guestOf host: JobID?, isTrial: Bool, now: Date) {
        blocked[job.id] = nil
        if var paused = active[job.id] {
            if let since = paused.pausedSince { given[job.id, default: []].append(since...max(since, now)) }
            paused.isRendering = true
            paused.breakFor = nil
            paused.pausedSince = nil
            paused.guestOf = nil
            active[job.id] = paused
        } else {
            var starting = Active(began: now)
            starting.guestOf = host
            starting.isTrial = isTrial
            active[job.id] = starting
        }
        // On disk before the program starts, so a restart knows to look for it.
        _ = try? store.change(job.id) {
            $0.state = .rendering
            $0.startedAt = $0.startedAt ?? now
            $0.reason = nil
        }
        let id = job.id
        Task {
            do {
                let performance = try await self.performance(for: job)
                let outcome = await performance.run { await self.shouldPause(id) }
                await self.ended(id, outcome)
            } catch {
                await self.ended(id, .failed((error as? ChildProcess.LaunchFailure)?.sentence ?? "\(error)"))
            }
        }
    }

    private func performance(for job: JobRecord) async throws -> any Performance {
        if let ready = active[job.id]?.performance { return ready }
        // A turn was made when its caller asked for it.
        let made: any Performance
        if job.request.isTurn {
            guard let turn = turns[job.id] else { throw CallerGone() }
            made = turn
        } else {
            made = try await stage(job)
        }
        active[job.id]?.performance = made
        return made
    }

    /// Asked by a job between two frames.
    private func shouldPause(_ id: JobID) -> Bool {
        guard let job = active[id] else { return true }
        if job.breakFor != nil || job.isStopping || (job.isTrial && job.framesStarted > 0) { return true }
        active[id]!.framesStarted += 1
        return false
    }

    private func ended(_ id: JobID, _ outcome: JobRun.Outcome) async {
        let now = clock()
        guard let job = active[id] else { return }
        switch outcome {
        case .paused where !job.isStopping && !job.isTrial:
            active[id]!.isRendering = false
            active[id]!.isLoaded = await job.performance?.group != nil
            active[id]!.breakFor = nil
            active[id]!.pausedSince = now
        case .paused:
            await job.performance?.close()
            active[id] = nil
            _ = try? store.change(id) { $0.state = job.isStopping ? .paused : .waiting }
        case .blocked(let reason):
            active[id] = nil
            blocked[id] = (reason, now.addingTimeInterval(30))
            _ = try? store.change(id) { if !$0.state.hasEnded { $0.state = .waiting } }
        case .inTheWay(let reason):
            active[id] = nil
            _ = try? store.change(id) {
                $0.state = .paused
                $0.reason = reason
            }
        case .needsApproval:
            active[id] = nil
            _ = try? store.change(id) { $0.state = .needsApproval }
        case .finished, .failed:
            active[id] = nil
            turns[id] = nil
            _ = try? store.change(id) {
                // Cancelled while it ran: that is how it ended.
                guard !$0.state.hasEnded else { return }
                $0.state = outcome == .finished ? .finished : .failed
                $0.endedAt = now
                if case .failed(let reason) = outcome { $0.reason = reason }
            }
        }
        await decide()
    }

    // MARK: Changes by people and agents

    public func add(_ request: JobRecord.Request, placement: Placement = .automatic) async throws -> JobRecord
    {
        let job = try store.add(request, placement: placement, at: clock())
        await decide()
        return try store.job(job.id) ?? job
    }

    /// Puts a script's turn in line, and returns once it may start.
    public func turn(_ request: JobRecord.Request, placement: Placement = .automatic, group: pid_t?)
        async throws
        -> (JobID, TurnRun)
    {
        let job = try store.add(request, placement: placement, at: clock())
        let turn = TurnRun()
        turns[job.id] = turn
        await decide()
        await turn.turn(for: group)
        return (job.id, turn)
    }
    /// Pauses a job after the frame it is on.
    public func pause(_ id: JobID) async throws {
        if active[id]?.isRendering == true {
            active[id]!.isStopping = true
            return
        }
        await active[id]?.performance?.close()
        active[id] = nil
        try store.change(id) { if !$0.state.hasEnded { $0.state = .paused } }
        await decide()
    }

    /// Puts a job that was paused, held, failed or cancelled back in line. Finished frames stay finished.
    public func resume(_ id: JobID) async throws {
        active[id]?.isStopping = false
        blocked[id] = nil
        let failed = try store.frames(of: id).filter { $0.state == .failed }.map(\.frame)
        if active[id] == nil { try store.forget(failed, of: id) }
        try store.change(id) {
            guard $0.state != .finished, $0.state != .rendering, $0.state != .needsApproval else { return }
            $0.state = .waiting
            $0.endedAt = nil
            $0.reason = nil
            if $0.placement == .byHand(.hold) { $0.placement = .automatic }
        }
        await decide()
    }

    public func cancel(_ id: JobID) async throws {
        let now = clock()
        let performance = active[id]?.performance
        try store.change(id) {
            guard !$0.state.hasEnded else { return }
            $0.state = .cancelled
            $0.endedAt = now
        }
        await performance?.abort()
        // A script that is still waiting has to hear about it too.
        await turns.removeValue(forKey: id)?.abort()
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
    public var isBusy: Bool { !active.isEmpty || !((try? store.queue()) ?? []).isEmpty }

    public func state(of job: JobRecord) -> (state: JobReport.State, reason: String?) {
        switch job.state {
        case .finished: return (.finished, nil)
        case .failed: return (.failed, job.reason)
        case .cancelled: return (.cancelled, nil)
        case .needsApproval: return (.needsApproval, "The test frames are ready")
        case .paused: return (.paused, job.reason)
        case .waiting, .rendering: break
        }
        if let running = active[job.id] {
            return running.isRendering ? (.rendering, nil) : (.pausedForJob, sentence(job.id))
        }
        if let wait = blocked[job.id] { return (.paused, wait.reason) }
        if leftOver[job.id] != nil {
            return (.waiting, "Waiting for its earlier program to finish its frame")
        }
        return (job.placement == .byHand(.hold) ? .held : .waiting, sentence(job.id))
    }

    private func sentence(_ id: JobID) -> String? {
        reasons[id]?.sentence { other in
            (try? store.job(other))?.request.name ?? "job \(other)"
        }
    }

    public func line(of id: JobID) -> Int? { line.firstIndex(of: id) }
    public func current(_ id: JobID) async -> JobRun.Current? { await active[id]?.performance?.current }
}

private struct CallerGone: Error, CustomStringConvertible {
    var description: String { "The terminal that asked for this turn was closed" }
}

extension JobRecord {
    /// The frames of the whole job, as far as anyone knows yet.
    var frames: FrameSet? { request.frames ?? findings.scene?.frames }
    /// Whether one frame can be rendered by itself.
    var canSplit: Bool {
        !request.isTurn && (request.frameCommand != nil || BlenderCommand.isBlender(request.command))
    }
}
