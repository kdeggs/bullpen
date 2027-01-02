import BullpenCore
import BullpenFrames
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
    struct Active {
        var performance: (any Performance)?
        let program = LastProgram()
        let began: Date
        /// How long it has rendered, up to the last time it stood still.
        var rendered: Double = 0
        var renderingSince: Date?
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
        /// Its trial frame failed and has tries left.
        var triesAgain = false
        /// It renders frames of its own right, so the requests to start it are over. One that comes later isn't: a job in the
        /// background still gives way to others.
        var hasBegun = false
        var framesStarted = 0
        /// Its script ended, and only its task still has to find out.
        var isOver = false
        var pausedSince: Date?
        /// Since when it loads its program again, which had to close for another job.
        var reloadsSince: Date?
        /// What its program holds right now.
        var memory: Int64 = 0
        var folder: String?
    }

    /// A program that an earlier service started. It belongs to nobody now, and still uses the Mac.
    struct LeftOver {
        var program: ProcessIdentity
        var workload: Workload
        var isTurn: Bool
        /// A whole command was running. Nobody can say any more whether it did all of its work.
        var isUncertain: Bool
        /// Whoever asked for this turn has heard that its script may start.
        var isScriptNamed = false
        /// Since when it is gone, for a script whose caller may still say how it ended.
        var goneSince: Date?
        /// A script that stands still at its checkpoint. It has no place until it goes on.
        var isStandingStill = false
        /// The checkpoints that wait to hear whether it may go on.
        var atCheckpoint: [CheckedContinuation<Bool, Never>] = []
    }

    let store: Store
    private let mac: any MacReader
    private let stage: Stage
    let clock: @Sendable () -> Date
    private let stopLeftOver: @Sendable (ProcessIdentity) async -> Void
    public private(set) var settings: Settings
    private var limits: Limits { settings.limits }
    private let awake = KeepAwake()
    private(set) var isKeptAwake = false
    /// What keeps every job from rendering, as of the last look at the Mac.
    private var hold: MacHold?
    /// Until then nothing starts, because somebody replaces the service.
    private var updatesUntil: Date?
    /// Whether this version may still be undone, with the queue as it was before.
    private(set) var isOnTrial = false
    private var outsideSince: Date?
    private var lastReading: MacReading?
    /// Goes up with every decision, and with whatever leads to one.
    private var decisions = 0
    private var plan: (decision: Int, task: Task<FinishPlan, Never>)?
    private var isHot = false
    private var hotSince: Date?
    private var progress: [JobID: Progress] = [:]
    /// Resets up to here have been dealt with.
    private var lastReset: Date
    /// Reports with a time that hasn't come yet. The clock was wrong when they were written.
    private var misdated: Set<Date> = []
    /// Nothing starts before this, because of a GPU reset.
    private var resumesAt: Date
    /// Kept beside the settings. It isn't one that anybody can change.
    private static let resumesAtKey = "resumes-at"
    /// Somebody uses the Mac, and the owner wants one job at a time then.
    private var isOneAtATime = false
    /// Renders started outside Bullpen, as of the last look at the Mac.
    private var outside: [String] = []

    private(set) var active: [JobID: Active] = [:]
    /// Scripts that run inside a job, in the place it holds.
    var steps = Steps()
    /// Tasks of jobs that stand still, until there is something to do.
    private var asleep: [JobID: CheckedContinuation<Void, Never>] = [:]
    /// How jobs ended that couldn't be written down yet.
    private var ended: [JobID: JobRun.Outcome] = [:]
    private(set) var leftOver: [JobID: LeftOver] = [:]
    /// Scripts that asked for a turn, until they end.
    private var turns: [JobID: (run: TurnRun, caller: ProcessIdentity?)] = [:]
    /// Jobs that wait for something outside Bullpen, why, and when to look again.
    private var blocked: [JobID: (reason: String, until: Date)] = [:]
    private var reasons: [JobID: WaitReason] = [:]
    /// Why each job was blocked last, so that the log says it once and not with every try.
    private var lastReason: [JobID: String] = [:]
    /// Jobs that somebody paused and whose log says so, while their programs still close.
    private var notedPauses: Set<JobID> = []
    private var line: [JobID] = []
    private struct FrameTiming {
        /// As many changes the frames had when this was worked out.
        var changes: Int
        var last: [JobReport.Details.FrameTime]
        var timing: JobReport.Details.Timing?
    }
    /// Worked out once after every change, because clients ask every second.
    private var timings: [JobID: FrameTiming] = [:]
    private var summaries: [JobID: (changes: Int, summary: Store.FrameSummary)] = [:]
    private var frontSince: [JobID: Date] = [:]
    /// Requests whose answer is being carried out.
    private var answering: Set<Int> = []
    private var copies: Copies?
    private var powerReadAt: Date?
    /// How many changes the frames of a job had when flagged ones were looked for last.
    private var sentBackAt: [JobID: Int] = [:]
    /// How often it was asked whether the checks of a job are through.
    private var askedIfOver: [JobID: Int] = [:]
    private var trashing: Set<JobID> = []
    private var looks: Looks?
    /// The frames that somebody looks at now. Its versions tell this service from the one before.
    private var frameList: FramesAsk.Answer?
    private let start = UUID().uuidString.prefix(8)
    private var effects: (decision: Int, known: [String: ChangeRequest.Effect]) = (0, [:])
    /// Counts programs that went away.
    private var changes = 0
    private var isDeciding = false
    private var mustDecideAgain = false

    /// - Parameter stopLeftOver: Ends a program that an earlier service started.
    public init(
        store: Store, mac: any MacReader = ThisMac(), settings: Settings = Settings(),
        clock: @escaping @Sendable () -> Date = { Date() },
        stopLeftOver: @escaping @Sendable (ProcessIdentity) async -> Void = {
            await LeftOverProgram.stop($0)
        },
        stage: @escaping Stage
    ) throws {
        self.store = store
        self.mac = mac
        self.settings = settings
        self.clock = clock
        // Reports from before Bullpen was here say nothing about its jobs.
        let (now, past) = (clock(), try store.gpuResets())
        let last = past.last { $0 <= now } ?? now.addingTimeInterval(-settings.resetWait)
        lastReset = last
        // As it was decided then, because the setting may have changed since.
        let saved = try store.setting(Self.resumesAtKey).flatMap(Double.init)
        resumesAt =
            saved.map { Date(timeIntervalSince1970: $0) } ?? last.addingTimeInterval(settings.resetWait)
        self.stopLeftOver = stopLeftOver
        self.stage = stage
        for job in try store.withPrograms() {
            steps.restore(job.findings.steps ?? [], of: job.id)
            guard let program = job.findings.program else { continue }
            leftOver[job.id] = LeftOver(
                program: program, workload: job.request.workload, isTurn: job.request.isTurn,
                isUncertain: job.isWhole && [.rendering, .waiting].contains(job.state),
                isScriptNamed: job.findings.isScriptNamed == true, isStandingStill: job.isStandingStill)
            if job.isStandingStill { steps.rest(job.id, true) }
            // It was being stopped when the service went away.
            if job.state == .cancelled, !job.request.isTurn { Task { await stopLeftOver(program) } }
        }
        for job in try store.queue() {
            if let since = job.findings.frontSince { frontSince = [job.id: since] }
            try store.change(job.id) {
                if let since = $0.findings.breakSince {
                    // The Mac may have been off for a night. More than the share says nothing new.
                    let gone = min(max(0, clock().timeIntervalSince(since)), settings.limits.quickShare)
                    $0.findings.quickBreaks =
                        ($0.findings.quickBreaks ?? []) + [since...since.addingTimeInterval(gone)]
                    $0.findings.breakSince = nil
                }
                // The script of a turn isn't the service's own, and goes on without it.
                if $0.request.isTurn, $0.state != .stopping, $0.findings.program != nil {
                    if $0.isStandingStill, $0.state == .rendering { $0.state = .waiting }
                    return
                }
                $0 = $0.afterRestart
                if $0.state.hasEnded, $0.endedAt == nil { $0.endedAt = clock() }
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
        // Something has changed, so a plan from before is out of date, also if this one has to wait.
        decisions += 1
        // Only one decision at a time. Anything that changes meanwhile leads to another one right after.
        mustDecideAgain = true
        guard !isDeciding else { return }
        isDeciding = true
        defer { isDeciding = false }
        var rereads = 0
        while mustDecideAgain {
            mustDecideAgain = false
            // What a script holds while it stands still is there for it when it goes on.
            let standing = ((try? store.queue()) ?? []).filter { $0.isStandingStill && active[$0.id] == nil }
            let programs = Set(active.values.compactMap(\.program.identity))
                .union(standing.compactMap(\.findings.program))
            let before = Set(leftOver.values.map(\.program)).union(steps.programs)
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
        if let jobs = try? store.queue() {
            giveUpPlaces(jobs)
            moveRests(jobs, now)
        }
        guard var jobs = try? store.queue() else { return }
        let queued = Set(jobs.map(\.id))
        // A cancelled job isn't in the queue any more. It still counts until its program is gone.
        jobs += active.keys.filter { !queued.contains($0) }.compactMap { try? store.job($0) }
        for job in jobs { active[job.id]?.folder = job.request.folder ?? job.findings.folder }
        noteResets(reading.gpuResets, jobs, now)
        // The owner can shorten the wait. Making it longer is for the next reset.
        let until = min(resumesAt, lastReset.addingTimeInterval(settings.resetWait))
        let waitsForGPU = until > now
        if let end = updatesUntil, end <= now { updatesUntil = nil }
        hold =
            isOnTrial || updatesUntil != nil
            ? .updating : waitsForGPU ? .recoveringFromGPUReset(until: until) : settings.hold(reading)
        lastReading = reading
        decisions += 1
        outside = reading.outsideGPUJobs
        outsideSince = outside.isEmpty ? nil : outsideSince ?? now
        isHot = reading.isHot
        hotSince = isHot ? hotSince ?? now : nil
        noteTrouble(reading, now)
        progress = progress.filter { queued.contains($0.key) }
        isOneAtATime = settings.isOneAtATime(reading)
        let decision = decide(
            jobs.compactMap { facts(for: $0, reading, now: now) }, reading, queued: queued,
            isOneAtATime: isOneAtATime,
            now: now)
        reasons = decision.waiting
        if reading.outsideGPUJobs.isEmpty,
            let own = leftOver.filter({ !$1.isStandingStill }).keys.filter({ isOneAtATime || hasGPU($0) })
                .min()
                ?? steps.running.keys.min()
        {
            // A program of ours that outlasted its job, or the service that started it, is nothing from outside.
            for (id, reason) in reasons where reason == .outsideRender { reasons[id] = .turn(after: own) }
        }
        line = decision.line
        // An update isn't a turn for anybody, so the first in line keeps the time it has waited.
        if hold != .updating { noteFront(decision.front, now) }
        for id in active.keys where active[id]!.mustRender { active[id]!.breakFor = decision.breaks[id] }
        for id in decision.close.keys {
            active[id]?.mustClose = true
            wake(id)
        }
        for id in decision.start {
            guard let job = jobs.first(where: { $0.id == id }) else { continue }
            start(job, guestOf: decision.guests[id], isTrial: decision.trials.contains(id), now: now)
        }
        // Also through the wait after a GPU reset. A Mac that fell asleep then would stop the queue for the night.
        isKeptAwake =
            active.values.contains { $0.mustRender } || leftOver.values.contains { !$0.isStandingStill }
            || ((waitsForGPU || hold == .updating) && !queued.isEmpty)
        awake.set(isKeptAwake)
    }

    /// A reset ends whatever used the GPU, and often another one follows. So everything waits a while, and from then on
    /// one GPU job runs at a time, until the owner raises the limit again.
    private func noteResets(_ resets: [Date], _ jobs: [JobRecord], _ now: Date) {
        // Somebody set the clock back. What was in the future says nothing any more.
        if lastReset > now.addingTimeInterval(5) { (lastReset, resumesAt) = (now, now) }
        for at in resets.sorted() where at > lastReset && !misdated.contains(at) {
            guard at <= now.addingTimeInterval(5) else {
                misdated.insert(at)
                continue
            }
            lastReset = at
            resumesAt = at.addingTimeInterval(settings.resetWait)
            try? store.record(gpuReset: at)
            try? store.set(Self.resumesAtKey, to: "\(resumesAt.timeIntervalSince1970)")
            let wasInUse = jobs.contains { job in
                job.request.workload == .gpu && !job.state.hasEnded && job.startedAt.map { $0 <= at } ?? false
            }
            // A reset doesn't matter any more if no job was using the GPU and the wait after it is over.
            guard wasInUse || resumesAt > now else { continue }
            var text = "The GPU was reset"
            if settings.limits.graphicsJobs > 1 {
                settings.limits.graphicsJobs = 1
                try? store.set("gpu-jobs", to: "1")
                text += ". From now on, one GPU job runs at a time"
            }
            for id in active.keys where active[id]!.mustRender && hasGPU(id) {
                store.note(.gpuReset, text, for: id, at: now)
            }
        }
    }

    /// Asks the scheduler, and lets steps inside jobs run if they have the GPU.
    private func decide(
        _ facts: [JobFacts], _ reading: MacReading, queued: Set<JobID>, isOneAtATime: Bool, now: Date
    ) -> Scheduler.Decision {
        for id in steps.waiting.keys where holder(of: id) == nil {
            steps.answerWaiting(of: id, .needsOwnTurn)
        }
        var facts = facts
        var limits = limits
        // One job at a time is what one GPU job at a time does, when every job counts as one.
        if isOneAtATime { limits.graphicsJobs = 1 }
        let stray = countSteps(&facts)
        let outside = reading.outsideGPUJobs.count + stray
        let (real, onRecord) = (facts, leftOver.filter { !$1.isStandingStill })
        let fromBefore = programsFromBefore(reading)
        func snapshot(lentTo lent: Set<JobID>) -> QueueSnapshot {
            var facts = real
            for index in facts.indices where isOneAtATime || lent.contains(facts[index].id) {
                facts[index].workload = .gpu
            }
            let left = onRecord.count { $1.workload == .gpu || lent.contains($0) || isOneAtATime }
            return QueueSnapshot(
                now: now,
                mac: MacState(
                    totalMemory: reading.totalMemory, freeMemory: reading.freeMemory,
                    outsideGraphicsJobs: outside + left, hold: hold),
                limits: limits, order: settings.order, jobs: facts,
                standingStill: queued.subtracting(facts.map(\.id)), fromBefore: fromBefore)
        }
        let wishes = steps.waiting.keys.compactMap { id -> GraphicsWish? in
            guard hasPlace(id), steps.running[id] == nil, !hasGPU(id) else { return nil }
            // A script in a terminal of its own goes on after the update, and its step can wait for that.
            if updatesUntil != nil, (try? store.job(id))?.request.isTurn != false { return nil }
            return steps.wish(of: id).map { GraphicsWish(job: id, since: $0) }
        }
        let used =
            outside + onRecord.values.count { $0.workload == .gpu }
            + real.count { $0.isRendering && $0.workload == .gpu }
        // The update waits for the jobs around these steps, so they get the GPU as if it weren't there.
        let isForUpdate =
            updatesUntil != nil && !isOnTrial
            && min(resumesAt, lastReset.addingTimeInterval(settings.resetWait)) <= now
            && settings.hold(reading) == nil
        let (lent, decision) = Scheduler.decide(
            lendingTo: wishes, free: limits.graphicsJobs - used, evenIfHeld: isForUpdate
        ) { lent in
            let snapshot = snapshot(lentTo: lent)
            return (snapshot, Scheduler.decide(snapshot))
        }
        // A script that runs through the wait after a reset still doesn't start anything new on the GPU.
        var isAfterReset: Bool { if case .recoveringFromGPUReset = hold { true } else { false } }
        for id in steps.waiting.keys where hasPlace(id) && !isAfterReset {
            if lent.contains(id) || steps.running[id] != nil || hasGPU(id) { startSteps(of: id) }
        }
        return decision
    }

    /// Steps that run on the GPU count with the job around them. Returns how many count themselves, because that job stands
    /// still or is over.
    private func countSteps(_ facts: inout [JobFacts]) -> Int {
        var stray = 0
        for id in steps.running.keys where leftOver[id]?.workload != .gpu {
            let isResting = steps.resting.contains(id)
            if let index = facts.firstIndex(where: { $0.id == id }), facts[index].isRendering || isResting {
                // A job that stands still at a checkpoint needs the GPU when it goes on.
                facts[index].workload = .gpu
            } else if isResting {
                continue
            } else if leftOver[id] == nil || !isOneAtATime {
                stray += 1
            }
        }
        return stray
    }

    /// Whether the place of a job is one on the GPU.
    private func hasGPU(_ id: JobID) -> Bool { (try? store.job(id))?.request.workload == .gpu }

    /// Forgets the left-over programs that are gone.
    private func letGo(_ reading: MacReading, askedAbout before: Set<ProcessIdentity>) {
        let gone = before.subtracting(reading.stillRunning)
        for id in steps.end({ gone.contains($0.program) && gone.contains($0.caller) }) { record(id) }
        for (id, left) in leftOver where left.goneSince != nil && reading.stillRunning.contains(left.program)
        {
            leftOver[id]!.goneSince = nil
        }
        for (id, left) in leftOver
        where before.contains(left.program) && !reading.stillRunning.contains(left.program) {
            let isFromBefore = left.program.session != ProcessIdentity.thisSession
            if left.isTurn, !isFromBefore {
                let since = left.goneSince ?? clock()
                leftOver[id]?.goneSince = since
                guard clock().timeIntervalSince(since) >= 5 else { continue }
            }
            do {
                try store.change(id) {
                    if $0.findings.program == left.program { $0.findings.program = nil }
                    if left.isTurn, !$0.state.hasEnded {
                        $0.state = .failed
                        $0.endedAt = clock()
                        $0.reason =
                            "Bullpen restarted while the command was running, so its result isn't known"
                    }
                    // Running it again could write over what it made. After a restart of the Mac it was surely cut off.
                    guard left.isUncertain, !isFromBefore, $0.state == .waiting else { return }
                    $0.state = .paused
                    $0.reason =
                        "Bullpen restarted while this was running and can't tell whether it finished. "
                        + "Resuming starts the command again from the beginning"
                }
                forget(id)
            } catch {
                // Tried again with the next decision.
            }
        }
    }

    /// Forgets a program from before a restart. A checkpoint that still waits hears that its turn is over.
    private func forget(_ id: JobID) {
        for one in leftOver.removeValue(forKey: id)?.atCheckpoint ?? [] { one.resume(returning: false) }
    }

    /// What the programs that an earlier service started hold and need. A script can have most of its memory ahead of it.
    private func programsFromBefore(_ reading: MacReading) -> [ProgramFromBefore] {
        leftOver.sorted { $0.key < $1.key }.compactMap { id, left in
            guard !left.isStandingStill, active[id] == nil, reading.stillRunning.contains(left.program),
                let job = try? store.job(id)
            else { return nil }
            return ProgramFromBefore(
                job: id, memoryNeed: job.memoryNeed, memoryUsed: reading.memory[left.program] ?? 0)
        }
    }

    /// Notes how much memory each job holds, and remembers the most once it has rendered a frame.
    private func measure(_ reading: MacReading) {
        for (id, job) in active {
            // Between two programs it holds nothing, and will need all of it again.
            active[id]!.memory = job.program.identity.flatMap { reading.memory[$0] } ?? 0
        }
        let held =
            active.map { ($0, $1.memory) }
            + leftOver.filter { active[$0.key] == nil }.map { ($0, reading.memory[$1.program] ?? 0) }
        for (id, memory) in held {
            let hasRendered = (try? store.frames(of: id).contains { $0.state == .done }) ?? false
            guard let record = try? store.job(id), memory > record.findings.memoryBytes ?? 0,
                // Anything that can't be split into frames is measured as a whole, while it runs.
                hasRendered || record.request.isTurn || record.isWhole
            else { continue }
            _ = try? store.change(id) { $0.findings.memoryBytes = memory }
        }
    }

    /// `nil` for a job that can neither run nor start now.
    private func facts(for job: JobRecord, _ reading: MacReading, now: Date) -> JobFacts? {
        let running = active[job.id]
        if running == nil {
            guard job.state == .waiting, ended[job.id] == nil else { return nil }
            if let left = leftOver[job.id], !left.isStandingStill || left.goneSince != nil { return nil }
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
        return JobFacts(
            id: job.id, phase: phase, workload: job.request.workload, placement: job.placement,
            placedAt: job.placedAt, waitingSince: max(job.addedAt, job.findings.overranAt ?? .distantPast),
            frontSince: frontSince[job.id],
            // On a break, its program holds what it has used so far, and goes on with that.
            memoryNeed: job.isStandingStill || running?.mustRender == false
                ? job.findings.memoryBytes ?? job.request.memoryBytes : job.memoryNeed,
            memoryUsed: running?.memory
                ?? (job.isStandingStill ? job.findings.program.flatMap { reading.memory[$0] } : nil) ?? 0,
            forecast: forecast(job, isOpen: running != nil), loadingTime: job.findings.loadingSeconds ?? 0,
            canBreak: job.request.allowPauses && !job.isWhole && running?.mustLeave != true
                && (!job.request.isTurn || job.findings.offersPauses == true),
            quickTimeGiven: quickTime(of: job, now), guestOf: running?.guestOf,
            waitsFor: Set(job.request.waitsFor),
            freeDisk: freeSpace(job.request.folder ?? job.findings.folder),
            isWithinSetHours: mayRun(job, isOpen: running != nil, now: now))
    }

    /// Seconds this render has lost to quick jobs within the last hour.
    private func quickTime(of job: JobRecord, _ now: Date) -> Double {
        let since = now.addingTimeInterval(-limits.quickWindow)
        let current = [active[job.id]?.pausedSince, active[job.id]?.reloadsSince].compactMap(\.self).min()
        let breaks = (job.findings.quickBreaks ?? []) + (current.map { [$0...max($0, now)] } ?? [])
        return breaks.reduce(0) { total, time in
            total + max(0, time.upperBound.timeIntervalSince(max(time.lowerBound, since)))
        }
    }

    /// Writes down a break that is over, so that it also counts after a restart.
    private func charge(_ id: JobID, since start: Date, _ now: Date) {
        let window = now.addingTimeInterval(-limits.quickWindow)
        _ = try? store.change(id) {
            $0.findings.quickBreaks =
                ($0.findings.quickBreaks ?? []).filter { $0.upperBound > window } + [start...max(start, now)]
            $0.findings.breakSince = nil
        }
    }

    /// Writes down that the Mac got hot or ran out of memory, once for each job that rendered then. It comes and goes, so
    /// it counts as one until it has been away for a while, also across a restart.
    private func noteTrouble(_ reading: MacReading, _ now: Date) {
        func note(
            _ kind: JobEvent.Kind, _ seen: WritableKeyPath<JobRecord.Findings, Date?>,
            _ text: (JobID) -> String
        ) {
            for id in active.filter({ $0.value.mustRender }).keys.sorted() {
                guard let last = try? store.job(id)?.findings[keyPath: seen] else {
                    store.note(kind, text(id), for: id, at: now)
                    _ = try? store.change(id) { $0.findings[keyPath: seen] = now }
                    continue
                }
                let age = now.timeIntervalSince(last)
                if age > 10 * 60 { store.note(kind, text(id), for: id, at: now) }
                // Often enough to know that it goes on.
                if age > 2 * 60 { _ = try? store.change(id) { $0.findings[keyPath: seen] = now } }
            }
        }
        if reading.isHot { note(.hot, \.hotAt) { _ in "The Mac got hot, so macOS slowed it down" } }
        if reading.isShortOfMemory {
            note(.lowMemory, \.shortOfMemoryAt) { id in
                let used = active[id]?.memory ?? 0
                return "macOS ran low on memory" + (used > 0 ? ". This job used \(Words.memory(used))" : "")
            }
        }
    }

    /// The first in line keeps its waiting time over a restart. Otherwise it could wait forever on a service that is
    /// restarted often.
    private func noteFront(_ front: JobID?, _ now: Date) {
        guard frontSince.keys.first != front else { return }
        for id in frontSince.keys { _ = try? store.change(id) { $0.findings.frontSince = nil } }
        frontSince = [:]
        guard let front else { return }
        frontSince = [front: now]
        _ = try? store.change(front) { $0.findings.frontSince = now }
    }

    /// Long renders wait for their hours, if the owner set any. So does one that nobody can estimate.
    private func mayRun(_ job: JobRecord, isOpen: Bool, now: Date) -> Bool {
        guard let hours = settings.hours else { return true }
        if hours.contains(now) { return true }
        switch forecast(job, isOpen: isOpen) {
        case .seconds(let seconds): return seconds <= Settings.longRender
        case .needsTrial, .unknown: return false
        }
    }

    private func freeSpace(_ folder: String?) -> Int64? { folder.flatMap(mac.freeSpace) }

    func forecast(_ job: JobRecord, isOpen: Bool) -> Forecast {
        let progress = try? progress(of: job)
        let left = job.frames.map { $0.subtracting(progress?.over ?? FrameSet()).count }
        let loading = isOpen ? 0 : job.findings.loadingSeconds ?? 0
        // The middle, because the ends of the range are there for doubt.
        if let estimate = estimate(job) {
            let (least, most) = (estimate.least, estimate.most)
            return .seconds(least > 0 ? (least * most).squareRoot() : most / 2)
        }
        if let left, let done = progress?.done, !done.isEmpty {
            return .seconds(Double(left) * done.reduce(0) { $0 + $1.seconds } / Double(done.count) + loading)
        }
        if let expected = job.request.expectedSeconds { return .seconds(expected) }
        if let left, let past = job.findings.pastSecondsPerFrame {
            return .seconds(Double(left) * past + loading)
        }
        if let past = job.findings.pastSeconds { return .seconds(past) }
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
            if let since = paused.pausedSince {
                charge(id, since: since, now)
                // Loading it again is part of what the break costs.
                if !paused.isLoaded, !job.request.isTurn { active[id]!.reloadsSince = now }
            }
            store.note(.resumed, "Resumed", for: id, at: now)
            active[id]!.mustRender = true
            active[id]!.renderingSince = now
            active[id]!.breakFor = nil
            active[id]!.pausedSince = nil
            active[id]!.guestOf = nil
            wake(id)
            return
        }
        if leftOver[id]?.isStandingStill == true { return goOn(id, now: now) }
        // On record first. If that isn't possible, it doesn't start, and the next decision tries again.
        let started = try? store.change(id) {
            guard $0.state == .waiting else { return }
            $0.state = .rendering
            $0.startedAt = $0.startedAt ?? now
            $0.reason = nil
            if $0.request.isTurn {
                // One that was paused by hand has named its script already.
                $0.findings.program = $0.findings.program ?? turns[id]?.caller
                $0.findings.caller = turns[id]?.caller
            }
        }
        guard let started, started.state == .rendering else { return }
        if blocked[id] == nil {
            store.note(
                .started,
                isTrial
                    ? "Rendering one trial frame, to measure it"
                    : job.startedAt == nil ? "Started" : "Continued", for: id, at: now)
        }
        lastReason[id] = blocked[id]?.reason
        blocked[id] = nil
        var one = Active(began: now)
        one.renderingSince = now
        one.guestOf = host
        one.isTrial = isTrial
        one.folder = job.request.folder ?? job.findings.folder
        if job.request.isTurn { one.program.identity = started.findings.program }
        active[id] = one
        Task { await drive(started) }
        // A job of single frames may still find its drive missing. See `shouldPause`.
        if host == nil, !job.canSplit {
            active[id]!.hasBegun = true
            try? store.endRequestsToStart(id)
        }
        if isTrial { stopTrial(of: id, began: one.program, after: limits.quickJob) }
    }

    /// Lets a script go on that has stood still since before a restart.
    private func goOn(_ id: JobID, now: Date) {
        let job = try? store.change(id) {
            guard $0.state == .waiting else { return }
            $0.state = .rendering
            $0.reason = nil
            $0.findings.standsStill = nil
        }
        guard let job, job.state == .rendering else { return }
        store.note(.resumed, "Resumed", for: id, at: now)
        steps.rest(id, false)
        leftOver[id]!.isStandingStill = false
        answerCheckpoints(of: id, true)
    }

    private func answerCheckpoints(of id: JobID, _ mayGoOn: Bool) {
        let waiting = leftOver[id]?.atCheckpoint ?? []
        leftOver[id]?.atCheckpoint = []
        for one in waiting { one.resume(returning: mayGoOn) }
    }

    /// Between two frames of a script that got its turn before a restart. It stands still if it did so before, or if
    /// somebody paused it. Returns whether it may go on.
    func checkpointFromBefore(_ id: JobID) async throws -> Bool {
        while leftOver[id]?.isStandingStill == false {
            guard let job = try store.job(id), !job.state.hasEnded else { return false }
            guard job.state == .paused else { return true }
            // On record before anybody else gets its place.
            if (try? store.change(id) { $0.findings.standsStill = true }) != nil {
                leftOver[id]!.isStandingStill = true
                steps.rest(id, true)
                store.note(.paused, "Paused", for: id, at: clock())
            } else {
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // It may have ended while it asked.
        guard leftOver[id] != nil else { return false }
        decideSoon()
        return await withCheckedContinuation { leftOver[id]!.atCheckpoint.append($0) }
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

    /// The pause before a trial frame is tried again, in seconds.
    static let beforeNextTrial: TimeInterval = 10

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
            if job.request.isTurn, try store.job(id)?.state != .paused, let turn = turns[id]?.run {
                // It was stopped at a checkpoint. The script has to hear that, and only its end frees the place.
                await turn.interrupt()
            }
            if active[id]!.isOver, outcome == .paused {
                // The script ended while it was on its way out. Its run says how.
                outcome = await performance.run(willRun: { _ in }, shouldPause: { true })
            }
            await performance.close()
        } catch let failure as ChildProcess.LaunchFailure {
            outcome = failure.mayPass ? .blocked(failure.sentence) : .failed(failure.sentence)
        } catch let missing as NotThere {
            outcome = .blocked(missing.sentence)
        } catch {
            outcome = .failed("\(error)")
        }
        if outcome == .paused, active[id]!.triesAgain {
            // Whatever went wrong may pass, and a GPU reset is noticed by then.
            blocked[id] = (
                "The trial frame failed and will be tried again",
                clock().addingTimeInterval(Self.beforeNextTrial)
            )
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
        let willRun = willRun(id, inputs: await lookAtInputs(of: job))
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
                if job.request.isTurn {
                    // Right before it hears that it may go on, and not when that is decided. Until then it stands still.
                    let isWritten = await insist(
                        id, until: { active[id]!.mustLeave }, change: { $0.findings.standsStill = nil })
                    guard isWritten else { continue }
                }
                let outcome = await performance.run(willRun: willRun) { await self.shouldPause(id) }
                guard outcome == .paused, !active[id]!.isTrial else { return outcome }
                let isLoaded = await performance.isLoaded
                if active[id]!.isOver { continue }
                active[id]!.isLoaded = isLoaded
                if !isLoaded, !job.request.isTurn {
                    changes += 1
                    active[id]!.program.identity = nil
                    active[id]!.memory = 0
                    // After a restart, nobody has to wonder how a program ended that isn't running now.
                    _ = try? store.change(id) { $0.findings.program = nil }
                }
                if job.request.isTurn {
                    // Before anybody else gets its place, so that a restart knows who has it.
                    let isWritten = await insist(
                        id, until: { active[id]!.isOver || active[id]!.isLeaving },
                        change: { $0.findings.standsStill = true })
                    guard isWritten, !active[id]!.isOver else { continue }
                }
                let isForJob = active[id]!.breakFor != nil
                let other = active[id]!.breakFor.flatMap { try? store.job($0) }?.request.name
                let isNoted = store.note(
                    .paused, other.map { "Paused for \($0)" } ?? "Paused", for: id, at: clock())
                if isNoted, other == nil, (try? store.job(id))?.state == .paused { notedPauses.insert(id) }
                active[id]!.mustRender = false
                active[id]!.breakFor = nil
                // Only what other jobs take counts as given to them, and not a wait for power or room.
                active[id]!.pausedSince = isForJob ? clock() : nil
                if let since = active[id]!.pausedSince {
                    _ = try? store.change(id) { $0.findings.breakSince = since }
                }
                active[id]!.rendered += active[id]!.renderingSince.map { clock().timeIntervalSince($0) } ?? 0
                active[id]!.renderingSince = nil
                decideSoon()
            } else {
                await withCheckedContinuation { asleep[id] = $0 }
            }
        }
        return .paused
    }

    /// Writes down what a restart must not miss, and tries again for as long as the queue file refuses. Returns whether
    /// it is written.
    private func insist(
        _ id: JobID, until isPointless: () -> Bool, change: (inout JobRecord) -> Void
    ) async -> Bool {
        while !isPointless() {
            if (try? store.change(id, change)) != nil { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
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

    /// What became of the files of a job while it waited. `nil` if nothing has to be written down. The client looks at
    /// those of a turn.
    private func lookAtInputs(of job: JobRecord) async -> Inputs.Found? {
        guard !job.request.isTurn, job.looksAtInputs, let inputs = job.request.inputs else { return nil }
        return await Inputs.changes(since: inputs)
    }

    /// Writes down what the caller of a turn has found right before it started the script.
    func keep(filesChanged: [FileChange]?, of id: JobID) {
        guard let filesChanged, !filesChanged.isEmpty else { return }
        try? store.keep(Inputs.Found(changed: filesChanged), of: id, at: clock())
    }

    /// Puts each program on record before it runs, so a restart always knows to look for it.
    ///
    /// - Parameter inputs: What to write down with the first one. A job can start and then wait for a drive, and until a
    ///   program runs, its files can still be saved again.
    private func willRun(_ id: JobID, inputs: Inputs.Found?) -> ChildProcess.WillRun {
        let (last, isTrial, clock) = (active[id]!.program, active[id]!.isTrial, clock)
        return { [store] pid in
            guard let identity = ProcessTable.identity(of: pid) else { throw NotFound() }
            guard try store.change(id, { $0.findings.program = identity }) != nil else { throw NotFound() }
            last.identity = identity
            // Nothing that the job needs, so it runs in any case.
            if let inputs { try? store.keep(inputs, of: id, isTrial: isTrial, at: clock()) }
        }
    }

    /// The limit can go down while more GPU jobs than that are rendering. Jobs that can't pause, or refuse to, keep their
    /// places. Of the others, the ones that began last make room.
    private func isOverLimit(_ id: JobID) -> Bool {
        let rendering = active.filter { $0.value.mustRender && !$0.value.mustLeave && hasGPU($0.key) }
        guard rendering.count > limits.graphicsJobs else { return false }
        let able = rendering.filter { id, _ in
            (try? store.job(id)).map { $0.whyNoPause == nil && $0.request.allowPauses } ?? false
        }.sorted { ($0.value.began, $0.key) < ($1.value.began, $1.key) }
        let places = max(0, limits.graphicsJobs - (rendering.count - able.count))
        return able.dropFirst(places).contains { $0.key == id }
    }

    /// Jobs whose programs run or stand still right now.
    func withPrograms() -> Set<JobID> { Set(active.keys).union(leftOver.keys) }

    /// What some jobs waited for may be there now, so they don't wait for the next look.
    func lookAgain(at jobs: [JobID]) async {
        for id in jobs { blocked[id]?.until = .distantPast }
        await decide()
    }

    /// Asked by a job between two frames.
    private func shouldPause(_ id: JobID) -> Bool {
        guard let job = active[id], !job.mustLeave else { return true }
        let isRetrying = job.performance?.isRetrying == true
        if !isRetrying, let since = job.reloadsSince {
            active[id]!.reloadsSince = nil
            charge(id, since: since, clock())
        }
        // It took longer than it promised, and the render it went in for has given all it has to.
        if let host = job.guestOf, active[host]?.pausedSince != nil, let long = try? store.job(host),
            quickTime(of: long, clock()) >= limits.quickShare,
            (try? store.job(id))?.request.allowPauses == true
        {
            // From here on it isn't quick, and the render it held up comes first, even if this one is older.
            _ = try? store.change(id) { $0.findings.overranAt = clock() }
            return true
        }
        if job.isTrial, job.framesStarted > 0 {
            active[id]!.triesAgain = isRetrying
            return true
        }
        if job.breakFor != nil { return true }
        // The scheduler lets it go on once there is room again.
        if let free = freeSpace(job.folder), free < limits.lowestDiskSpace { return true }
        // An update doesn't touch the script of a turn, so there is nothing to wait for.
        if let hold, hold != .updating || (try? store.job(id))?.request.isTurn != true { return true }
        if isOneAtATime,
            let first = active.filter({ $0.value.mustRender && !$0.value.mustLeave }).min(by: {
                ($0.value.began, $0.key) < ($1.value.began, $1.key)
            }), first.key != id
        {
            // The one that began first goes on.
            return true
        }
        if hasGPU(id), isOverLimit(id) { return true }
        if settings.hours != nil, let record = try? store.job(id), !mayRun(record, isOpen: true, now: clock())
        {
            return true
        }
        if !isRetrying {
            active[id]!.framesStarted += 1
            // Now it has all it needs to render. Early frames, a trial frame or a gap between two frames of another job
            // don't bring the rest forward, so somebody may still have to decide about that.
            if !job.hasBegun, !job.isTrial, job.guestOf == nil, let record = try? store.job(id),
                record.request.testFrames == nil || record.isApproved
            {
                active[id]!.hasBegun = true
                try? store.endRequestsToStart(id)
            }
        }
        return false
    }

    // MARK: Ending

    /// Writes down how jobs ended. What can't be written stays here, and the next decision tries again.
    private func writeDownEnds() {
        for (id, outcome) in ended {
            let now = clock()
            do {
                var before: JobRecord.State?
                let job = try store.change(id) {
                    before = $0.state
                    let wasAgain = $0.findings.again?.before != nil
                    Self.end(&$0, with: outcome, at: now)
                    if $0.state == .finished, before != .finished, !wasAgain {
                        $0.findings.sendsBack = settings.rerendersFlagged
                    }
                }
                ended[id] = nil
                if let job { noteEnd(of: job, before: before, outcome, at: now) }
                if case .blocked(let reason) = outcome, job?.state == .waiting {
                    blocked[id] = (reason, now.addingTimeInterval(30))
                }
                if job?.state.hasEnded ?? true { turns[id] = nil }
                if job?.state == .cancelled { stayAsBefore(id) }
            } catch { continue }
        }
    }

    private func noteEnd(
        of job: JobRecord, before: JobRecord.State?, _ outcome: JobRun.Outcome, at now: Date
    ) {
        func note(_ kind: JobEvent.Kind, _ text: String) { store.note(kind, text, for: job.id, at: now) }
        if case .blocked(let reason) = outcome, job.state == .waiting {
            if lastReason[job.id] != reason { note(.blocked, reason) }
            return
        }
        lastReason[job.id] = nil
        let isNoted = notedPauses.remove(job.id) != nil
        switch job.state {
        case .finished: note(.finished, "Completed")
        case _ where outcome == .asBefore && job.state != .finished:
            note(.changed, "The chosen frames were re-rendered. The job returned to its previous state")
        case .failed: note(.failed, "Failed. \(job.reason ?? "The log of the program may say why")")
        case .needsApproval: note(.needsApproval, "\(testsReady(job.id)). The job needs approval")
        case .paused:
            if let reason = job.reason {
                note(.paused, "Paused. \(reason)")
            } else if !isNoted {
                note(.paused, "Paused")
            }
        // A cancel is noted when somebody asks for it.
        case .cancelled where before == .stopping: note(.cancelled, "Stopped after the current frame")
        default: break
        }
    }

    /// The record may say more than the outcome, because people changed their minds while the program was closing.
    static func end(_ job: inout JobRecord, with outcome: JobRun.Outcome, at now: Date) {
        // A script that is paused at its checkpoint is still there.
        if outcome == .paused, job.isStandingStill {
            if job.state == .rendering { job.state = .waiting }
            return
        }
        job.findings.program = nil
        job.findings.standsStill = nil
        guard !job.state.hasEnded else { return }
        if job.state == .stopping, outcome != .finished, outcome != .asBefore {
            job.state = .cancelled
            job.endedAt = now
            job.reason = outcome == .paused ? Self.stoppedBetween : nil
            return
        }
        // Somebody chose frames while it was closing. It renders them and then ends as it would have now.
        // If they stopped it after that, it stops.
        if job.findings.again?.new != nil, job.state != .stopping {
            let end: JobRecord.Again.End? =
                switch outcome {
                case .finished: .init(state: .finished)
                case .failed(let reason): .init(state: .failed, reason: reason)
                default: nil
                }
            if end != nil || outcome == .asBefore || outcome == .needsApproval {
                if job.state != .paused { job.state = .waiting }
                job.findings.again!.before = job.findings.again!.before ?? end
                job.findings.again!.new = nil
                return
            }
        }
        switch outcome {
        case .finished:
            job.state = .finished
            job.endedAt = now
            job.reason = nil
            job.findings.framesThere = nil
            job.findings.again = nil
        case .asBefore:
            let before = job.findings.again?.before
            job.state = before?.state ?? .finished
            job.endedAt = now
            job.reason = before?.reason
            job.findings.again = nil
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
        try await add(request, placement: placement, usual: nil)
    }
    /// - Parameter usual: Where its folder comes from. It is chosen here, because only one job is added at a time.
    func add(_ request: JobRecord.Request, placement: Placement, usual: UsualPlace?) async throws -> JobRecord
    {
        var request = request
        if let usual { request.folder = try usual.folder(beside: store.everyJob(), now: clock()) }
        let job = try store.add(request, placement: placement, at: clock())
        try store.change(job.id) { $0.findings.isPlacedByOwner = request.sender.isPerson }
        try useThePast(for: job)
        store.note(.added, "Added by \(request.sender.name)", for: job.id, at: clock())
        await decide()
        return try store.job(job.id) ?? job
    }

    /// An agent may put its job behind another one of its own, and never past somebody else's. The line changes, so this
    /// is looked at with every decision.
    private func giveUpPlaces(_ jobs: [JobRecord]) {
        func isWaiting(_ job: JobRecord) -> Bool { active[job.id] == nil && job.state == .waiting }
        for job in jobs where isWaiting(job) && job.findings.isPlacedByOwner != true {
            guard case .byHand(.after(let target)) = job.placement else { continue }
            let others = jobs.filter { isWaiting($0) && !job.request.sender.owns($0.request.sender) }
            let front = jobs.first { $0.id == target }
            let passes: Bool
            if let front, front.startedAt == nil, active[target] == nil {
                // It comes first in any case. While it can't start, the job behind it waits as well.
                guard isWaiting(front), front.placement != .byHand(.hold),
                    let place = line.firstIndex(of: target)
                else { continue }
                passes = others.contains { other in
                    other.addedAt < job.addedAt && line.firstIndex(of: other.id).map { $0 > place } ?? false
                }
            } else {
                // The place behind a job that has started or ended is the top of the line.
                passes = !others.isEmpty
            }
            if passes { _ = try? store.change(job.id) { $0.placement = .automatic } }
        }
    }

    /// The last job with the same command says how much memory and time this one will need.
    private func useThePast(for job: JobRecord) throws {
        guard let past = try past(like: job) else { return }
        try store.change(job.id, past)
    }

    /// What an earlier job like this one tells about it.
    private func past(like job: JobRecord) throws -> ((inout JobRecord) -> Void)? {
        guard let past = try store.past(like: job) else { return nil }
        let times = try store.frames(of: past.id).filter { $0.state == .done }.compactMap(\.seconds)
        return {
            // A run that was cut short may not have reached its peak.
            if past.state == .finished || !times.isEmpty {
                $0.findings.memoryBytes = past.findings.memoryBytes
            }
            $0.findings.loadingSeconds = past.findings.loadingSeconds
            if !times.isEmpty {
                $0.findings.pastSecondsPerFrame = times.reduce(0, +) / Double(times.count)
            } else if past.state == .finished, let start = past.startedAt, let end = past.endedAt {
                $0.findings.pastSeconds = end.timeIntervalSince(start)
            }
        }
    }

    /// Whether an earlier service handed this turn out, and its script may still run.
    func isTurnFromBefore(_ id: JobID) -> Bool { leftOver[id]?.isTurn == true }
    /// Whether that script renders, or may do so at any moment.
    private func isRunningFromBefore(_ id: JobID) -> Bool {
        leftOver[id].map { $0.isTurn && !$0.isStandingStill } ?? false
    }

    /// Puts a script's turn in line. The caller waits for `itsTurn`, and calls `endTurn` once the script has ended.
    ///
    /// - Parameter caller: The program that asked. The script is one of its children.
    public func turn(
        _ request: JobRecord.Request, placement: Placement = .automatic, caller: ProcessIdentity?
    ) async throws -> (JobID, TurnRun) {
        // Who asks again never heard that an earlier service let it start, so no script runs in that turn.
        for (id, left) in leftOver where left.isTurn && !left.isScriptNamed && left.program == caller {
            try store.change(id) {
                $0.findings.program = nil
                guard !$0.state.hasEnded else { return }
                $0.state = .cancelled
                $0.endedAt = clock()
            }
            forget(id)
        }
        let job = try store.add(request, placement: placement, at: clock())
        try store.change(job.id) { $0.findings.isPlacedByOwner = request.sender.isPerson }
        let turn = TurnRun()
        turns[job.id] = (turn, caller)
        store.note(.added, "Added by \(request.sender.name)", for: job.id, at: clock())
        await decide()
        return (job.id, turn)
    }

    public func endTurn(_ id: JobID, _ outcome: JobRun.Outcome) async {
        guard let turn = turns[id] else {
            // Handed out by an earlier service.
            if leftOver[id]?.isTurn == true {
                forget(id)
                ended[id] = outcome
                await decide()
            }
            return
        }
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
        if active[id]?.mustRender == true || isRunningFromBefore(id), let job = try store.job(id),
            let why = job.whyNoPause
        {
            throw Refusal(description: "\(job.request.name) can't pause, because \(why). It can be cancelled")
        }
        try store.change(id) { if !$0.state.hasEnded { $0.state = .paused } }
        // The break for another job is over. From now on it stands still because somebody wants that.
        if let since = active[id]?.pausedSince {
            charge(id, since: since, clock())
            active[id]?.pausedSince = nil
        }
        active[id]?.mustLeave = true
        wake(id)
        await decide()
    }

    /// Puts a job that was paused, held, failed or cancelled back in line. Finished frames stay finished.
    ///
    /// - Parameter replacing: Whether files that are in the way make room. They are kept apart, not deleted.
    public func resume(_ id: JobID, replacing: Bool = false) async throws {
        guard !trashing.contains(id) else { throw Self.isTrashing(id) }
        // While it renders only chosen frames, nobody asked for the others.
        if let job = try store.job(id), !job.rendersOnlyAgain {
            // Frames that went to the Trash are missing again, unless the job is complete anyway.
            let isMissing =
                job.state.hasEnded && job.state != .finished && job.findings.again?.before?.state != .finished
            let again = try store.frames(of: id).filter {
                $0.state == .failed || (isMissing && $0.state == .done && $0.files.isEmpty)
            }
            try store.forget(again.map(\.frame), of: id)
        }
        // Between frames it can go straight on. If its program is closing already, it gets back in line.
        let goesOn = active[id].map { !$0.isLeaving } ?? isRunningFromBefore(id)
        let job = try store.change(id) {
            if replacing { $0.request.replaces = true }
            $0.findings.failedTries = nil
            $0.findings.failedStarts = nil
            if $0.state.hasEnded { $0.findings.wentOn = true }
            if $0.state.hasEnded, var again = $0.findings.again {
                again.frames = again.frames.union(again.failed ?? FrameSet())
                (again.failed, again.inARow, again.reason) = (nil, nil, nil)
                // A job that hadn't finished now goes on with everything that is left.
                if again.before?.state != .finished { again.before = nil }
                $0.findings.again = again
            }
            if $0.placement == .byHand(.hold) { $0.placement = .automatic }
            guard $0.state != .finished, $0.state != .rendering, $0.state != .needsApproval else { return }
            $0.state = goesOn ? .rendering : .waiting
            $0.endedAt = nil
            $0.reason = nil
            $0.findings.isRemoved = nil
        }
        if goesOn, job?.state == .rendering, active[id]?.isTrial == false { active[id]!.mustLeave = false }
        blocked[id] = nil
        notedPauses.remove(id)
        await decide()
    }

    /// Renders finished or failed frames once more, and changes no other one.
    func rerender(_ id: JobID, _ frames: FrameSet) async throws {
        guard let job = try store.job(id) else { return }
        guard job.state != .stopping else {
            throw Problem(
                .notPossibleNow, "\(job.request.name) stops after this frame. Ask again once it has stopped")
        }
        guard !trashing.contains(id) else { throw Self.isTrashing(id) }
        let known = try store.frames(of: id)
        let others = frames.subtracting(FrameSet(known.map(\.frame)))
        let failed = FrameSet(known.filter { $0.state == .failed }.map(\.frame))
        guard others.isEmpty else {
            throw Problem(
                .badRequest,
                "\(job.request.name) has no finished \(others.count == 1 ? "frame" : "frames") \(others)")
        }
        // There would be nothing to go back to if the new version fails. A finished job has nothing left to resume, so
        // there a new version is the only way on.
        if job.state != .finished, let waits = job.findings.inTheWay?.intersection(frames), !waits.isEmpty {
            let (isOne, name) = (waits.count == 1, job.request.name)
            throw Problem(
                .notPossibleNow,
                "\(isOne ? "Frame \(waits)" : "Frames \(waits)") of \(name) \(isOne ? "is" : "are") rendered and \(isOne ? "waits" : "wait"), because files with the same names are in the output folder. Move those files and resume the job, or replace them:  bullpen resume \(id) --replace. Then ask again"
            )
        }
        // Of a frame in the Trash there is no earlier version to go back to.
        try store.forget(
            known.filter { $0.state == .done && $0.files.isEmpty && frames.contains($0.frame) }.map(\.frame),
            of: id)
        let now = clock()
        try store.change(id) {
            var again = $0.findings.again ?? JobRecord.Again()
            if $0.state.hasEnded {
                $0.findings.wentOn = true
                $0.findings.isRemoved = nil
                // What is left of an earlier choice isn't asked for any more.
                (again.frames, again.failed, again.new) = (frames, nil, nil)
                again.failedBefore = failed.isEmpty ? nil : failed
                again.before = again.before ?? .init(state: $0.state, reason: $0.reason)
            } else {
                again.frames = again.frames.union(frames)
                let failed = again.failed?.subtracting(frames)
                again.failed = failed?.isEmpty == false ? failed : nil
            }
            (again.inARow, again.reason, again.askedAt) = (nil, nil, now)
            again.new = frames.union(again.new ?? FrameSet())
            $0.findings.again = again
            for frame in $0.findings.failedTries?.keys.filter(frames.contains) ?? [] {
                $0.findings.failedTries?[frame] = nil
            }
        }
        try store.unmark(frames, of: id)
        // What kept it from starting before may be over.
        blocked[id] = nil
        let words = "\(frames.count == 1 ? "Frame" : "Frames") \(frames)"
        store.note(.changed, "\(words) will be re-rendered", for: id, at: clock())
        if job.state.hasEnded || job.state == .needsApproval {
            try store.change(id) {
                guard $0.state.hasEnded || $0.state == .needsApproval else { return }
                ($0.state, $0.endedAt, $0.reason) = (.waiting, nil, nil)
                $0.findings.failedTries = nil
                $0.findings.failedStarts = nil
                // Its old place says nothing any more, and one on hold would wait for somebody.
                if case .byHand = $0.placement { $0.placement = .automatic }
                $0.placedAt = clock()
            }
        }
        await decide()
    }

    /// Sends frames back once that the checks found something wrong with, if the owner wanted that when the job ended.
    public func sendBackFlagged() async {
        guard settings.rerendersFlagged, var ended = try? store.endedLast(20) else { return }
        // Their commands wait for this.
        ended += ((try? store.jobsWithCommandDue()) ?? []).filter { due in !ended.contains { $0.id == due.id }
        }
        // Not the wrong size. A finished frame has the size of its scene, so then somebody has changed the scene.
        let wrong: Set<FrameFlag.Kind> = [.transparent, .oneColor, .jump, .gpuReset]
        for job in ended
        where job.state == .finished && job.findings.sendsBack == true && !job.request.isTurn && !job.isWhole
        {
            // Every few seconds, so only what has changed since.
            let changes = store.frameChanges(of: job.id)
            guard sentBackAt[job.id] != changes,
                let answer = try? await frames(of: job.id, since: nil), answer.framesLeft == 0
            else { continue }
            sentBackAt[job.id] = changes
            let flagged = FrameSet(
                // Each frame is sent back only once, and not at all if somebody has already rendered it again by hand.
                (answer.frames ?? []).filter { frame in
                    frame.isAgain != true && frame.flags?.contains { wrong.contains($0.kind) } == true
                }.map(
                    \.frame)
            ).subtracting(job.findings.sentBack ?? FrameSet())
            guard !flagged.isEmpty else { continue }
            var isStillWanted = false
            _ = try? store.change(job.id) {
                // The command for the end may work with the frames by now.
                guard $0.state == .finished, $0.findings.sendsBack == true else { return }
                isStillWanted = true
                $0.findings.sentBack = flagged.union($0.findings.sentBack ?? FrameSet())
            }
            if isStillWanted { try? await rerender(job.id, flagged) }
        }
    }

    /// Whether a job is over for good: its program is gone, every frame is copied that should be, and no frame goes back
    /// because of what the checks find.
    ///
    /// Asked every two seconds, but not while the Mac sleeps. Checks that can't go on, such as on a drive that is away,
    /// hold it up for an hour of that at most. Copies hold it up until they are there, because the command may delete
    /// the frames.
    func isOver(_ job: JobRecord) -> Bool {
        guard active[job.id] == nil, leftOver[job.id] == nil else { return false }
        guard (try? store.copiesLeft(of: job.id)) == 0 else { return false }
        guard settings.rerendersFlagged, job.state == .finished, job.findings.sendsBack == true,
            !job.request.isTurn, !job.isWhole, sentBackAt[job.id] != store.frameChanges(of: job.id)
        else { return true }
        askedIfOver[job.id, default: 0] += 1
        return askedIfOver[job.id]! > 1800
    }

    /// New versions that a cancelled job didn't get into their place, such as on a full drive, aren't coming any more.
    private func stayAsBefore(_ id: JobID) {
        guard let earlier = try? store.job(id)?.findings.again?.earlier else { return }
        let placing = ((try? store.frames(of: id)) ?? []).filter {
            $0.state == .placing && earlier[$0.frame] != nil
        }
        _ = try? store.change(id, with: placing.map { earlier[$0.frame]! }) {
            $0.findings.again?.earlier = nil
            for new in placing where new.digest != nil {
                $0.findings.unfinished = ($0.findings.unfinished ?? [:]).merging([new.frame: new]) { $1 }
            }
        }
    }

    /// - Parameter why: For whoever submitted the job.
    public func cancel(_ id: JobID, why: String? = nil) async throws {
        let now = clock()
        let job = try store.change(id) {
            guard !$0.state.hasEnded else { return }
            $0.state = .cancelled
            $0.endedAt = now
            $0.reason = why
        }
        guard job?.state == .cancelled else { return }
        // The ones that run count until they are gone.
        steps.answerWaiting(of: id, .cancelled)
        store.note(.cancelled, why.map { "Cancelled. \($0)" } ?? "Cancelled", for: id, at: now)
        // It still has to end, and may use the Mac until then.
        if leftOver[id]?.isStandingStill == true {
            steps.rest(id, false)
            leftOver[id]!.isStandingStill = false
            answerCheckpoints(of: id, false)
        }
        active[id]?.mustLeave = true
        if let turn = turns[id] {
            // Before its task closes it, so that the task waits until the script has stopped.
            await turn.run.interrupt()
            if active[id] == nil { turns[id] = nil }
        }
        leaveNow(id)
        if active[id] == nil { stayAsBefore(id) }
        if let left = leftOver[id], !left.isTurn {
            Task {
                await stopLeftOver(left.program)
                await decide()
            }
        }
        await decide()
    }

    enum SceneNow: Equatable {
        case same, changed
        /// The scene file that the command names, and nothing can render without it.
        case unreadable(String)
    }

    /// Whether the rest would show something else than the test frames that somebody has looked at.
    ///
    /// - Parameter patience: Somebody waits for the answer, and large caches take minutes to read. Then the dates have to
    ///   do: a file that was touched since the first of these frames began counts as changed. A drive that doesn't even
    ///   say that holds up the render later, and not the answer now.
    func scene(
        sinceTestsOf id: JobID, patience: Duration = .seconds(8),
        reading version: @escaping @Sendable ([URL]) -> String = { SceneVersion.of(files: $0).id }
    ) async -> SceneNow {
        guard let job = try? store.job(id), let files = job.findings.scene?.files, let scene = files.first,
            let tests = job.request.testFrames, let frames = try? store.frames(of: id)
        else { return .same }
        let seen = frames.filter { $0.state == .done && tests.contains($0.frame) }
        let versions = Set(seen.compactMap(\.scene))
        guard !versions.isEmpty else { return .same }
        let urls = files.map { URL(filePath: $0) }
        let start = seen.map { $0.at.addingTimeInterval(-($0.seconds ?? 0)) }.min() ?? job.addedAt
        // What nobody could read back then says nothing now either.
        let others = files.filter { job.findings.uncheckedFiles?.contains($0) != true }
        // A scene that a script builds has no file, and then the first one is something that it uses.
        let name = (scene as NSString).lastPathComponent
        let isNamed = job.request.command.contains { ($0 as NSString).lastPathComponent == name }
        let touched = await DriveWork.shared.run(in: "Dates \(scene)", patience: .seconds(2), wait: .init()) {
            _ in
            (isThere: access(scene, R_OK) == 0, any: others.contains { Self.wasTouched($0, since: start) })
        }
        if isNamed, let touched = try? touched?.get(), !touched.isThere { return .unreadable(scene) }
        // Apart from what a render asks about the same scene, which may take longer.
        let now = await DriveWork.shared.run(in: "Test \(scene)", patience: patience, wait: .init()) { _ in
            version(urls)
        }
        if let now = try? now?.get() { return versions == [now] ? .same : .changed }
        if (try? touched?.get())?.any == true { return .changed }
        store.note(
            .approved,
            "Bullpen couldn't compare the scene files in full, because they're too large or their drive is slow",
            for: id,
            at: clock())
        return .same
    }
    /// Also true if an older file took its place, because that is new for macOS.
    private static func wasTouched(_ file: String, since start: Date) -> Bool {
        var info = stat()
        guard stat(file, &info) == 0 else { return true }
        // Whole seconds, so one that was saved right before counts as older.
        return Double(max(info.st_mtimespec.tv_sec, info.st_ctimespec.tv_sec)) > start.timeIntervalSince1970
    }

    public func approve(_ id: JobID) async throws {
        store.note(.approved, "Test frames approved", for: id, at: clock())
        try store.change(id) {
            $0.isApproved = true
            if $0.state == .needsApproval { $0.state = .waiting }
        }
        await decide()
    }

    /// Whether the frames that somebody wants to see before the rest are over.
    func isAtRest(_ job: JobRecord) -> Bool {
        // Frames that somebody chose are wanted now.
        guard job.request.restInBackground == true, job.framesAgain == nil, let frames = job.frames,
            job.request.testFrames == nil || job.isApproved, let progress = try? progress(of: job)
        else { return false }
        let early = job.order(of: frames).early
        guard early.subtracting(progress.over).isEmpty, let known = try? store.frames(of: job.id) else {
            return false
        }
        // One can be rendered and not in its place yet.
        // Such a file waits for an answer, and must not keep the rest in front until then.
        return early.subtracting(FrameSet(known.filter { $0.state != .placing }.map(\.frame)))
            .subtracting(job.findings.inTheWay ?? FrameSet()).isEmpty
    }

    /// From then on, the rest runs only when nothing else can. A place that somebody chose before is for the early frames.
    private func moveRests(_ jobs: [JobRecord], _ now: Date) {
        // Somebody holds it on purpose, and in the background it would go on by itself. It moves once they resume it.
        for job in jobs where job.placement != .byHand(.hold) && isAtRest(job) {
            _ = try? store.change(job.id) {
                $0.placeRest(.background)
                $0.placedAt = now
            }
            store.note(.changed, "The rest runs in the background from here on", for: job.id, at: now)
        }
    }

    public func place(_ id: JobID, _ placement: Placement, byOwner: Bool = true) async throws {
        let now = clock()
        // The early frames are done, so a new place is for the rest of the job.
        let isForRest = try placement != .byHand(.hold) && store.job(id).map(isAtRest) == true
        try store.change(id) {
            $0.findings.isPlacedByOwner = byOwner
            if isForRest { $0.placeRest(placement) } else { $0.placement = placement }
            $0.placedAt = now
        }
        await decide()
    }

    public func set(_ settings: Settings) async {
        self.settings = settings
        await decide()
    }

    /// Changes one setting and saves it. Nothing waits in between, so two changes at once both count.
    func set(_ name: String, to text: String, isOwner: Bool = true) async throws {
        var changed = settings
        try changed.set(name, to: text)
        // It can cost every render on the GPU, also those of others.
        guard changed.limits.graphicsJobs <= settings.limits.graphicsJobs || isOwner else {
            throw Problem(
                .needsApproval,
                "Only the owner of this Mac can raise the number of GPU jobs at once, because too many can cause a GPU reset. They can do that in the app, under Settings"
            )
        }
        try store.set(name, to: try Settings.key(name).typed(changed))
        settings = changed
        await decide()
    }

    /// Makes room for another service, for as long as somebody keeps asking. Returns what still has to end.
    public func prepareUpdate(for time: TimeInterval = 15) async -> [JobRecord] {
        updatesUntil = clock().addingTimeInterval(time)
        await decide()
        // One that has ended counts until that is written down.
        return Set(active.filter { $0.value.mustRender || $0.value.isLeaving }.keys).union(ended.keys)
            .sorted()
            .compactMap { try? store.job($0) }.filter { !$0.request.isTurn }
    }

    /// Nothing starts while a new version is on trial, because the queue may still go back to how it was.
    public func setOnTrial(_ isOnTrial: Bool) async {
        self.isOnTrial = isOnTrial
        await decide()
    }

    /// The update is over, or somebody called it off.
    public func endUpdate() async {
        guard updatesUntil != nil else { return }
        updatesUntil = nil
        await decide()
    }

    /// Ends a job after the frame it is on. Finished frames stay. Without a program, it ends right away.
    public func stop(_ id: JobID) async throws {
        guard let running = active[id], running.mustRender, !running.isLeaving else {
            return try await cancel(id, why: isBetweenFrames(id) ? Self.stoppedBetween : nil)
        }
        if let job = try store.job(id), let why = job.whyNoPause {
            throw Refusal(
                description:
                    "\(job.request.name) can't stop after a frame, because \(why). It can be cancelled")
        }
        try store.change(id) { if !$0.state.hasEnded { $0.state = .stopping } }
        active[id]?.mustLeave = true
        wake(id)
        await decide()
    }

    /// What tells a stop from a cancel, which may cost a frame.
    private static let stoppedBetween = "Stopped between frames"
    /// Whether it has rendered, and ending it now cuts no frame off.
    private func isBetweenFrames(_ id: JobID) -> Bool {
        guard let job = try? store.job(id), !job.isWhole, !job.request.isTurn, job.startedAt != nil else {
            return false
        }
        // On a break for another job, it stands still. After a restart, its program may still be at it.
        return active[id].map { !$0.mustRender && !$0.isLeaving } ?? (leftOver[id] == nil)
    }

    // MARK: Telling

    public var gpuResetAt: Date? { (try? store.gpuResets())?.last }

    /// Whether anything needs the Mac to be looked at now and then.
    public var isBusy: Bool {
        !active.isEmpty || !ended.isEmpty || !leftOver.isEmpty || !steps.isEmpty
            || !((try? store.queue()) ?? []).isEmpty
    }

    public func state(of job: JobRecord) -> (state: JobReport.State, reason: String?) {
        if let running = active[job.id], !job.state.hasEnded {
            if job.state == .paused { return (.rendering, "Pausing after this frame") }
            if job.state == .stopping { return (.rendering, "Stopping after this frame") }
            if running.mustRender { return (.rendering, nil) }
            switch reasons[job.id] {
            case .mac, .setHours, .disk: return (.paused, sentence(job.id))
            default: return (.pausedForJob, sentence(job.id))
            }
        }
        if isRunningFromBefore(job.id), !job.state.hasEnded {
            return (.rendering, job.state == .paused ? "Pausing after this frame" : nil)
        }
        switch job.state {
        case .finished: return (.finished, nil)
        case .failed: return (.failed, job.reason)
        case .cancelled: return (.cancelled, job.reason)
        case .needsApproval: return (.needsApproval, testsReady(job.id))
        case .paused: return (.paused, job.reason)
        case .waiting, .rendering, .stopping: break
        }
        if let wait = blocked[job.id] { return (.paused, wait.reason) }
        if let left = leftOver[job.id], !left.isTurn {
            return (
                .waiting,
                left.isUncertain
                    ? "Bullpen restarted. The command it started before is still running"
                    : "Waiting for its earlier program to finish its frame"
            )
        }
        return (job.placement == .byHand(.hold) ? .held : .waiting, sentence(job.id))
    }

    /// Whether what it waits for goes away only when somebody does something.
    private func needsSomeone(_ id: JobID, _ seen: Set<JobID> = []) -> Bool {
        guard active[id] == nil, leftOver[id] == nil, blocked[id] == nil, !seen.contains(id) else {
            return false
        }
        func isStuck(_ other: JobID) -> Bool {
            guard active[other] == nil, let job = try? store.job(other), !job.state.hasEnded else {
                return false
            }
            return job.state == .paused || job.state == .needsApproval
                || needsSomeone(other, seen.union([id]))
        }
        switch reasons[id] {
        case .tooBig, .onHold: return true
        case .jobs(let others): return others.contains(where: isStuck)
        case .turn(let other):
            return (try? store.job(id))?.placement == .byHand(.after(other)) && isStuck(other)
        default: return false
        }
    }

    /// The jobs that have to end or take a break before this one can start, also through others in between.
    private func ahead(of id: JobID) -> Set<JobID> {
        var found: Set<JobID> = []
        var next = [id]
        while let one = next.popLast() {
            let others: [JobID] =
                switch reasons[one] {
                case .jobs(let ids): ids
                // While somebody uses the Mac, jobs wait that could otherwise run side by side. That ends by itself.
                case .turn(let other) where isOneAtATime && !(isGPUJob(one) && isGPUJob(other)): []
                case .turn(let other), .mustRunAlone(let other), .beingMeasured(let other),
                    .roomKeptFor(let other),
                    .nextBreak(let other), .closing(let other), .onBreak(let other):
                    [other]
                // Only if the one that runs has as much as is missing. Otherwise another program has to end.
                case .memory(let needs, let available) where active.count == 1:
                    active.keys.filter { memoryTaken(by: $0) >= needs - available }
                case .lowMemory(let free, let keep) where active.count == 1:
                    active.keys.filter { memoryTaken(by: $0) >= keep - free }
                default: []
                }
            next += others.filter { found.insert($0).inserted }
        }
        return found.subtracting([id])
    }

    private func isGPUJob(_ id: JobID) -> Bool { (try? store.job(id))?.request.workload == .gpu }

    /// What a job uses, or has been promised.
    private func memoryTaken(by id: JobID) -> Int64 {
        let job = try? store.job(id)
        return max(active[id]?.memory ?? 0, job?.memoryNeed ?? 0)
    }

    private func sentence(_ id: JobID) -> String? {
        reasons[id]?.sentence { other in
            (try? store.job(other))?.request.name ?? "job \(other)"
        }
    }

    /// The most memory a job can ever get on this Mac with the current settings.
    func mostMemory() async -> Int64? {
        await mac.read(ours: [], leftOver: []).map { $0.totalMemory - limits.memoryToKeepFree }
    }

    /// The turn a script holds or waits for, until it has ended.
    public func turnRun(_ id: JobID) -> TurnRun? { turns[id]?.run }
    func turnCaller(_ id: JobID) -> ProcessIdentity? { turns[id]?.caller }

    /// The programs of all jobs that are open now.
    func programs() -> [(program: ProcessIdentity, name: String, owner: Int)] {
        let own = active.compactMap { id, job in job.program.identity.map { (id, $0) } }
        return (own + leftOver.map { ($0, $1.program) }).sorted { $0.0 < $1.0 }.compactMap { id, program in
            (try? store.job(id)).map { (program, $0.request.name, id.number) }
        }
    }

    /// Also true while nobody knows.
    func hasBattery() async -> Bool {
        if lastReading == nil { await decide() }
        return lastReading.map { $0.power != nil } ?? true
    }

    /// Whether a render should be watched, so that its readings are there when somebody looks.
    public var isRendering: Bool { active.values.contains(where: \.mustRender) }

    /// Who uses the GPU now, and what keeps everything else from starting.
    public func usingTheGPU() -> ([MacReport.Render], hold: String?) {
        let own = active.keys.sorted().compactMap { id -> MacReport.Render? in
            guard active[id]!.mustRender, let job = try? store.job(id),
                job.request.workload == .gpu || steps.running[id] != nil
            else { return nil }
            return .init(name: job.request.name, job: id)
        }
        let before = leftOver.keys.sorted().compactMap { id -> MacReport.Render? in
            guard !leftOver[id]!.isStandingStill,
                leftOver[id]!.workload == .gpu || steps.running[id] != nil, let job = try? store.job(id)
            else { return nil }
            return .init(name: job.request.name, job: id)
        }
        // A step can outlast the job around it.
        let steps = steps.running.keys.sorted().compactMap { id -> MacReport.Render? in
            guard active[id]?.mustRender != true, leftOver[id]?.isStandingStill != false,
                !self.steps.resting.contains(id), let job = try? store.job(id)
            else { return nil }
            return .init(name: job.request.name, job: id)
        }
        return (
            own + before + steps + outside.map { .init(name: $0) }, hold.map { WaitReason.mac($0).sentence() }
        )
    }

    /// Every finished frame, with what the checks found. Worked out once after every change.
    func frames(of id: JobID, since: String?) async throws -> FramesAsk.Answer {
        guard let job = try store.job(id) else { throw Problem(.noSuchJob, "There is no job \(id)") }
        await looks?.want(id)
        let resets = try store.gpuResets().count
        let scene = job.findings.version ?? ""
        let marked = try store.marked(of: id)
        let version = "\(start)-\(id)-\(store.frameChanges(of: id))-\(resets)-\(marked)-\(scene)"
        if version != frameList?.version {
            let known = try store.framesWithLooks(of: id)
            let duringReset =
                job.request.workload == .gpu
                ? try store.frames(of: id, .duringReset) ?? FrameSet() : FrameSet()
            let folder = job.findings.folder ?? job.request.folder
            var size: (Int, Int)?
            // Chosen frames can come from a scene with another size since. Then the frames themselves say what is usual.
            let isMixed = known.contains { $0.frame.isAgain }
            if !isMixed, let one = job.findings.scene?.size {
                size = (one.width, one.height)
            }
            let loading = job.findings.loadingSeconds ?? 0
            // A long job takes a moment, and the queue must not wait for it.
            let frames = await Task.detached(priority: .utility) { [size] in
                Self.checked(
                    known, duringReset, Set(marked.frames), of: job, loading: loading, size: size, in: folder)
            }.value
            frameList = .init(version: version, frames: frames, framesLeft: known.count { !$0.isSeen })
        }
        guard var answer = frameList, answer.version == version else {
            return try await frames(of: id, since: since)
        }
        if since == version { answer.frames = nil }
        return answer
    }

    /// Frames that didn't begin right after another one, because the program was opened in between.
    static func firstOnes(_ frames: [FrameRecord], loading: Double) -> Set<Int> {
        var (first, before): (Set<Int>, Date?) = ([], nil)
        for one in frames.sorted(by: { $0.at < $1.at }) {
            let began = one.at.addingTimeInterval(-(one.seconds ?? 0))
            if before.map({ began.timeIntervalSince($0) > max(2, loading / 2) }) ?? true {
                first.insert(one.frame)
            }
            before = one.at
        }
        return first
    }

    private static func checked(
        _ known: [Store.SeenFrame], _ duringReset: FrameSet,
        _ marked: Set<Int>, of job: JobRecord, loading: Double, size: (Int, Int)?, in folder: String?
    ) -> [FramesAsk.Frame] {
        let scene = job.findings.version
        let look = job.findings.scene?.look
        let resets = Set(duringReset.frames)
        let first = firstOnes(known.map(\.frame), loading: loading)
        let facts = known.map { one in
            FrameChecks.Facts(
                frame: one.frame.frame, seconds: one.frame.seconds, look: one.look,
                wasReset: resets.contains(one.frame.frame),
                isOlder: scene != nil && one.frame.scene != nil && one.frame.scene != scene,
                isFirst: first.contains(one.frame.frame))
        }
        let wanted = size.map { (width: $0.0, height: $0.1) }
        let flags = FrameChecks.flags(facts, size: wanted)
        let notMade = FrameChecks.notMade(facts, size: wanted)
        return zip(zip(known, facts), FrameChecks.changes(facts)).map { pair, change in
            let (one, facts) = pair
            let shown = shown(one.frame, in: folder)
            let isSceneKnown = scene != nil && one.frame.scene != nil
            let own = job.look(of: one.frame.scene)
            let notChecked = (notMade[shown.frame] ?? []) + (isSceneKnown ? [] : [.olderScene])
            return FramesAsk.Frame(
                frame: shown.frame, file: shown.file, seconds: shown.seconds, at: shown.at,
                bytes: one.frame.bytes,
                tries: one.frame.attempts, isMarked: marked.contains(shown.frame) ? true : nil,
                isAgain: one.frame.isAgain ? true : nil,
                flags: flags[shown.frame], notChecked: notChecked.isEmpty ? nil : notChecked,
                brightness: facts.look?.brightness,
                change: change, look: own == look ? nil : own, isChecked: one.frame.isChecked)
        }
    }

    /// Says so if some of them failed, because nobody can look at those.
    private func testsReady(_ id: JobID) -> String {
        guard let tests = try? store.job(id)?.request.testFrames,
            let failed = try? store.frames(of: id, .failed)?.intersection(tests), !failed.isEmpty
        else { return "The test frames are ready" }
        let which = "\(failed.count == 1 ? "frame" : "frames") \(failed) failed"
        return "Some test frames are ready, but \(which)"
    }

    /// Frames that are there and still render again.
    private func doneAgain(_ job: JobRecord) throws -> Int {
        guard let again = job.framesAgain else { return 0 }
        return try store.frames(of: job.id, .done)?.intersection(again).count ?? 0
    }

    /// How much the frames that are left will take, going by finished ones or by a past render of the same scene.
    private func sizeLeft(_ job: JobRecord, _ summary: Store.FrameSummary) -> (left: Int64, each: Int64)? {
        guard let frames = job.frames else { return nil }
        let each =
            summary.averageBytes
            ?? (try? store.past(like: job)).flatMap { try? store.frameSummary(of: $0.id).averageBytes }
        guard let each else { return nil }
        return (
            Int64(each * Double(max(0, frames.count - summary.done + ((try? doneAgain(job)) ?? 0)))),
            Int64(each)
        )
    }

    /// Says early that the drives will fill up. A job stops at the space that has to stay free.
    private func spaceWarnings(_ job: JobRecord, left: Int64, each: Int64) -> [String] {
        func drive(_ path: String) -> String {
            let parts = path.split(separator: "/").prefix(2)
            return parts.first == "Volumes" ? parts.joined(separator: "/") : ""
        }
        guard !job.state.hasEnded, let folder = job.request.folder ?? job.findings.folder else { return [] }
        let copies = (try? store.copiesLeft(of: job.id)).map { left + Int64($0) * each } ?? left
        let copyTo = job.request.copyTo
        let isSame = copyTo.map { drive($0) == drive(folder) } ?? false
        func warning(_ what: String, _ need: Int64, _ path: String, keep: Int64) -> String? {
            guard let free = freeSpace(path), need > 0 else { return nil }
            guard need > max(0, free - keep) else { return nil }
            return "\(what) need about \(Words.disk(need)). Their drive has \(Words.disk(free)) free"
                + (keep > 0 ? ", and \(Words.disk(keep)) of it stay free" : "")
        }
        return [
            warning(
                isSame ? "The frames that are left and their copies" : "The frames that are left",
                isSame ? left + copies : left, folder, keep: limits.lowestDiskSpace),
            // Copies go on until the drive is full.
            isSame ? nil : copyTo.flatMap { warning("The copies that are left", copies, $0, keep: 0) },
        ].compactMap(\.self)
    }

    /// How to ask for free space, and how much of it has to stay.
    var spaceToKeep: Int64 { limits.lowestDiskSpace }

    /// While the frames of a job go to the Trash, it must not start again.
    func beginTrash(_ id: JobID) throws {
        if let next = try store.queue().first(where: {
            $0.request.waitsFor.contains(id) && !$0.state.hasEnded
        }) {
            throw Problem(
                .notPossibleNow,
                "\(next.request.name) is waiting for job \(id) and may need its frames, so they can't be moved"
            )
        }
        guard try store.job(id)?.state.hasEnded == true, active[id] == nil, leftOver[id] == nil else {
            throw Problem(.notPossibleNow, "Job \(id) hasn't ended, so its frames can't be moved")
        }
        guard trashing.insert(id).inserted else { throw Self.isTrashing(id) }
    }
    func endTrash(_ id: JobID) { trashing.remove(id) }
    private static func isTrashing(_ id: JobID) -> Problem {
        Problem(
            .notPossibleNow, "The frames of job \(id) are being moved to the Trash. Ask again in a moment")
    }

    /// Adds up what the GPU uses while one render has it for itself. With another one beside it, nobody could say whose it
    /// is.
    public func note(gpuWatts: Double?, at now: Date = Date()) {
        defer { powerReadAt = now }
        guard let last = powerReadAt, now > last else { return }
        let using = active.filter {
            $0.value.mustRender && (try? store.job($0.key))?.request.workload == .gpu
        }.keys
        let isAlone = using.count == 1 && outside.isEmpty && leftOver.isEmpty && steps.running.isEmpty
        let seconds = now.timeIntervalSince(last)
        // Loading the scene isn't part of any frame.
        for id in using where active[id]?.performance?.current != nil {
            // After a sleep, nobody knows what happened in between.
            let watts = isAlone && seconds < 30 ? gpuWatts : nil
            _ = try? store.change(id) {
                if let watts {
                    $0.findings.energyJoules = ($0.findings.energyJoules ?? 0) + watts * seconds
                    $0.findings.energySeconds = ($0.findings.energySeconds ?? 0) + seconds
                } else {
                    $0.findings.unmeasuredSeconds = ($0.findings.unmeasuredSeconds ?? 0) + min(30, seconds)
                }
            }
        }
    }

    /// Only if nearly all of the render was measured.
    private func energy(of job: JobRecord) -> Double? {
        guard let joules = job.findings.energyJoules, let measured = job.findings.energySeconds,
            let progress = try? progress(of: job)
        else { return nil }
        let missed = job.findings.unmeasuredSeconds ?? 0
        // While no service ran, nobody counted what was missed either, but the frames say how long they took.
        let whole = max(measured + missed, progress.done.reduce(0) { $0 + $1.seconds })
        return measured > 60 && measured > 0.9 * whole ? joules / 3600 : nil
    }

    /// Who copies finished frames and looks at them, if anybody does.
    public func setHelpers(copies: Copies, looks: Looks) { (self.copies, self.looks) = (copies, looks) }

    /// A job as clients see it.
    ///
    /// - Parameter images: The newest one of each job in a list, so that they aren't looked up one by one.
    public func report(
        _ job: JobRecord, isDetailed: Bool = false, everyFrame: Bool = false,
        images: [JobID: JobImage]? = nil, plan: FinishPlan? = nil,
        log: @Sendable (JobRecord) -> String
    ) async throws -> JobReport {
        let summary = try summary(of: job.id)
        let (state, reason) = state(of: job)
        var report = JobReport(
            job: job.id, name: job.request.name, state: state, reason: reason,
            submittedBy: job.request.sender.name, addedAt: job.addedAt, startedAt: job.startedAt,
            endedAt: state.rawValue == job.state.rawValue || job.state.hasEnded ? job.endedAt : nil,
            command: isDetailed ? job.request.command : Self.shortened(job.request.command),
            folder: job.request.folder ?? job.findings.folder, log: job.request.isTurn ? nil : log(job),
            note: isDetailed ? job.request.note : job.request.note.map { String($0.prefix(200)) })
        if let frames = job.frames {
            report.framesDone = max(0, summary.done - (try doneAgain(job)))
            report.framesTotal = frames.count
        } else if job.canSplit {
            report.awaitsScene = true
        }
        if !job.state.hasEnded {
            report.timeLeft = timeLeft(job)
            let finish = plan?.finish[job.id]
            report.timeLeft?.earliestFinish = finish?.lowerBound
            report.timeLeft?.latestFinish = finish?.upperBound
        }
        if job.placement != .automatic { report.placement = job.placement }
        report.rerenders = job.framesAgain?.count
        let isAtWork =
            active[job.id].map { $0.mustRender || $0.isLeaving }
            ?? leftOver[job.id].map { !$0.isStandingStill }
        if isAtWork == true, !job.state.hasEnded { report.isAtWork = true }
        if job.state.hasEnded, job.findings.wentOn != true, let start = job.startedAt, let end = job.endedAt {
            report.took = end.timeIntervalSince(start)
        }
        report.program = job.findings.scene?.program
        report.engine = job.findings.scene?.engine
        report.width = job.findings.scene?.width
        report.height = job.findings.scene?.height
        // Without the file, its frames are shown as plain light, and the app says so.
        report.look = job.findings.scene?.look.flatMap {
            FileManager.default.fileExists(atPath: $0) ? $0 : nil
        }
        report.workload = job.request.workload
        report.memoryNeeded = job.memoryNeed
        report.secondsPerFrame = summary.averageSeconds
        report.latestFrame = summary.latest.map { Self.shown($0, in: report.folder) }
        if report.framesTotal == 1, let latest = summary.latest, let file = Self.main(latest.files),
            let stamp = FrameStamp.parts(latest.stamp, of: file, among: latest.files)
        {
            report.latestFrame?.bytes = stamp.bytes
            report.latestFrame?.savedAt = stamp.savedAt
        }
        report.image = try images.map { $0[job.id] } ?? store.image(of: job.id)
        let isStanding = job.state == .paused && active[job.id] == nil && !isRunningFromBefore(job.id)
        if isStanding || job.state == .needsApproval || state == .held || needsSomeone(job.id) {
            report.needsAnswer = true
        }
        if job.state != .finished { report.framesInTheWay = job.findings.inTheWay }
        guard isDetailed else { return report }
        let ahead = ahead(of: job.id)
        if !ahead.isEmpty, !job.state.hasEnded { report.behind = ahead.sorted() }

        var details = JobReport.Details()
        if report.image != nil { details.images = try store.images(of: job.id) }
        if let changed = job.findings.filesChanged, !changed.isEmpty { details.filesChanged = changed }
        let current = active[job.id]?.performance?.current
        details.current = current.map {
            .init(frame: $0.frame, began: $0.began, sample: $0.samplesDone, samples: $0.samples)
        }
        details.frames = job.frames
        details.framesFailed = try store.frames(of: job.id, .failed)
        details.framesUnchecked = try store.frames(of: job.id, .unchecked)
        details.framesRerendered = try store.frames(of: job.id, .rerendered)
        if job.request.workload == .gpu {
            details.framesDuringReset = try store.frames(of: job.id, .duringReset)
        }
        details.framesAgain = job.framesAgain
        details.gpuWattHours = energy(of: job)
        details.afterwards = job.request.afterwards
        details.testFrames = job.request.testFrames
        if job.state == .needsApproval, let tests = job.request.testFrames {
            // More than anybody looks at one by one.
            details.testResults = try store.finished(tests, of: job.id, limit: 50).map {
                Self.shown($0, in: report.folder)
            }
        }
        let known = try timing(of: job.id)
        details.timing = known.timing
        details.frameTimes = known.last.isEmpty ? nil : known.last
        if everyFrame {
            details.frameTimes = try store.frameTimes(of: job.id).compactMap { frame in
                frame.isDone ? frame.seconds.map { .init(frame: frame.frame, seconds: $0) } : nil
            }
        }
        details.memoryBytes = job.findings.memoryBytes
        details.waitsFor = job.request.waitsFor.isEmpty ? nil : job.request.waitsFor
        details.bytes = summary.bytes
        let size = sizeLeft(job, summary)
        // Nothing more comes from a job that has ended.
        details.bytesLeft = job.state.hasEnded ? nil : size?.left
        var warnings = job.findings.warnings ?? []
        if !job.state.hasEnded, job.state != .paused, !job.request.replaces {
            if let waits = job.findings.inTheWay {
                warnings.append(
                    "\(waits.count == 1 ? "Frame \(waits) is" : "Frames \(waits) are") rendered but \(waits.count == 1 ? "waits" : "wait"), because the output folder already has files with the same names. Bullpen will ask you about them before the job ends"
                )
            } else if let there = job.findings.framesThere {
                warnings.append(there.sentence)
            }
        }
        if let waits = job.findings.inTheWay, [.failed, .cancelled].contains(job.state),
            job.endedAt.map({ clock().timeIntervalSince($0) < Looks.isOld }) == true
        {
            warnings.append(
                "\(waits.count == 1 ? "Frame \(waits) is" : "Frames \(waits) are") rendered, but didn't get into the output folder because it already has files with the same names. Resume the job within \(Int(Looks.isOld / 86400)) days to use \(waits.count == 1 ? "it" : "them")"
            )
        }
        if !job.state.hasEnded { warnings += job.findings.scene?.warnings ?? [] }
        if let size { warnings += spaceWarnings(job, left: size.left, each: size.each) }
        if let to = job.request.copyTo {
            let left = try store.copiesLeft(of: job.id)
            details.copies = .init(folder: to, frames: summary.done - left, framesLeft: left)
            if left > 0, let problem = await copies?.problem(of: job.id) {
                details.copies?.problem = problem
                warnings.append("\(Words.count(left, "frame")) not copied yet. \(problem)")
            }
        }
        details.warnings = warnings.isEmpty ? nil : warnings
        details.pausesFor = active[job.id]?.mustRender == true ? active[job.id]?.breakFor : nil
        details.line = line.firstIndex(of: job.id).map { $0 + 1 }
        if let facts = job.findings.scene {
            var scene = JobReport.Details.Scene()
            scene.program = facts.program
            scene.engine = facts.engine
            scene.width = facts.width
            scene.height = facts.height
            scene.samples = facts.samples
            scene.format = facts.format
            scene.bitDepth = facts.bitDepth
            scene.fps = facts.fps
            scene.device = facts.device
            scene.noiseThreshold = facts.noiseThreshold
            scene.denoiser = facts.denoiser
            scene.shutter = facts.shutter
            scene.color = facts.color ?? facts.lookName
            scene.uncheckedFiles = job.findings.uncheckedFiles.flatMap { $0.isEmpty ? nil : $0.count }
            scene.isVersionKnown = facts.files.isEmpty ? nil : job.findings.version != nil
            if let now = job.findings.version {
                scene.olderFrames = try store.frames(of: job.id, .fromOtherScene(than: now))
            }
            if let file = facts.files.first, let saved = job.findings.sceneSavedAt, !job.state.hasEnded {
                // The drive of the scene may not answer, and this must.
                let place = "Look at \(file)"
                let now = await DriveWork.shared.run(in: place, patience: .seconds(1), wait: .init()) { _ in
                    JobRun.savedAt(URL(filePath: file))
                }
                if let now = try? now?.get(), now != saved { scene.changedAt = now }
            }
            if scene != .init() { details.scene = scene }
        }
        report.details = details
        return report
    }

    /// The image itself. Loose files, such as passes in subfolders, come after it.
    static func main(_ files: [String]) -> String? {
        files.min { ($0.count { $0 == "/" }, $0) < ($1.count { $0 == "/" }, $1) }
    }

    static func shown(_ frame: FrameRecord, in folder: String?) -> JobReport.LatestFrame {
        let file = main(frame.files)
        return .init(
            frame: frame.frame,
            file: file.flatMap { file in
                folder.map { URL(filePath: $0).appending(path: file).path(percentEncoded: false) }
            }, seconds: frame.seconds, at: frame.at)
    }

    private func summary(of job: JobID) throws -> Store.FrameSummary {
        let changes = store.frameChanges(of: job)
        if let known = summaries[job], known.changes == changes { return known.summary }
        let summary = try store.frameSummary(of: job)
        // Clients look at a few dozen jobs. More than that is a client going through the whole history.
        if summaries.count > 200 { summaries = [:] }
        summaries[job] = (changes, summary)
        return summary
    }

    /// How long the frames took, and the last 200 of them.
    private func timing(of job: JobID) throws -> FrameTiming {
        let changes = store.frameChanges(of: job)
        if let known = timings[job], known.changes == changes { return known }
        let times = try store.frameTimes(of: job).compactMap { frame in
            frame.isDone
                ? frame.seconds.map { JobReport.Details.FrameTime(frame: frame.frame, seconds: $0) } : nil
        }
        var found = FrameTiming(changes: changes, last: Array(times.suffix(200)))
        if let fastest = times.min(by: { $0.seconds < $1.seconds }),
            let slowest = times.max(by: { $0.seconds < $1.seconds })
        {
            func average(_ some: some Collection<JobReport.Details.FrameTime>) -> Double {
                some.reduce(0) { $0 + $1.seconds } / Double(some.count)
            }
            found.timing = .init(
                averageSeconds: average(times),
                recentSeconds: times.count < 10 ? nil : average(times.suffix(10)), fastest: fastest,
                slowest: slowest)
        }
        if timings.count > 20 { timings = [:] }
        timings[job] = found
        return found
    }

    /// A list of jobs has to stay small, however long their commands are.
    private static func shortened(_ command: [String]) -> [String] {
        var room = 1000
        let kept = command.prefix { word in
            room -= word.utf8.count
            return room >= 0
        }
        return kept.count == command.count ? command : kept + ["…"]
    }

    /// Whose job goes on with the script of a turn, and which program to look for after a restart.
    public func scriptStarted(_ id: JobID, _ script: ProcessIdentity) throws {
        guard turns[id] != nil || isTurnFromBefore(id) else { return }
        // `bullpen turn` says it again and again, and the queue file is only written for something new.
        if let left = leftOver[id], left.isScriptNamed, left.program == script { return }
        try store.change(id) {
            $0.findings.program = script
            $0.findings.isScriptNamed = true
        }
        active[id]?.program.identity = script
        leftOver[id]?.program = script
        leftOver[id]?.isScriptNamed = true
        leftOver[id]?.goneSince = nil
    }

    /// Whether a job in this place would overtake one that `isOthers` picks out.
    func overtaken(by id: JobID?, at placement: Placement, _ isOthers: (JobRecord) -> Bool) throws
        -> JobRecord?
    {
        let others = try store.queue().filter { $0.id != id && isOthers($0) }
        // Where it would be, and where it is now. A new job is behind everybody.
        let now = id.flatMap(line.firstIndex) ?? .max
        let new: Int
        switch placement {
        case .first:
            // This one can pause a render, too.
            if let running = others.first(where: { active[$0.id]?.mustRender == true }) { return running }
            new = -1
        case .byHand(.next): new = -1
        // Behind a job that has left the line already is the top of the line.
        case .byHand(.after(let other)): new = line.firstIndex(of: other) ?? -1
        case .automatic, .background, .byHand(.hold): return nil
        }
        return others.first { job in line.firstIndex(of: job.id).map { $0 > new && $0 < now } ?? false }
    }

    // MARK: Time left

    /// What a job has done so far, as far as forecasts need it.
    private struct Progress {
        var changes: Int
        /// Finished or set aside.
        var over: FrameSet
        /// In the order they finished.
        var done: [TimeEstimate.Frame]
        /// When the last few of them finished.
        var ends: [Date]

        /// Frames that render again are still to do.
        func without(_ again: FrameSet?) -> Progress {
            guard let again else { return self }
            var left = self
            left.over = over.subtracting(again)
            return left
        }
    }

    /// Read once after every change, because clients ask for the whole queue all the time.
    private func progress(of job: JobRecord) throws -> Progress {
        let changes = store.frameChanges(of: job.id)
        if let known = progress[job.id], known.changes == changes { return known.without(job.framesAgain) }
        let frames = try store.frameTimes(of: job.id)
        let done = frames.filter { $0.isDone && $0.seconds != nil }
        let found = Progress(
            changes: changes, over: FrameSet(frames.map(\.frame)),
            done: done.map { .init($0.frame, seconds: $0.seconds!) }, ends: done.suffix(20).map(\.at))
        progress[job.id] = found
        return found.without(job.framesAgain)
    }

    /// What the finished frames say about the rest.
    private func estimate(_ job: JobRecord) -> TimeEstimate? {
        guard let frames = job.frames, let progress = try? progress(of: job) else { return nil }
        let running = active[job.id]
        let current = running?.performance?.current.map { frame in
            TimeEstimate.Current(
                frame.frame, elapsed: clock().timeIntervalSince(frame.began),
                progress: frame.samplesDone.flatMap { done in
                    frame.samples.map { Double(done) / Double(max(1, $0)) }
                })
        }
        let isOpen = running.map { $0.mustRender || $0.isLoaded } ?? false
        return TimeEstimate(
            done: progress.done,
            left: job.rendersOnlyAgain
                ? job.framesAgain ?? FrameSet()
                : frames.subtracting(progress.over).union(job.framesAgain ?? FrameSet()),
            current: current,
            loading: isOpen ? 0 : job.findings.loadingSeconds ?? 0)
    }

    /// A likely reason why the last frames took longer than the ones before: something that began in between and still
    /// goes on. Never one that no reading shows.
    private func slowdown(_ job: JobRecord) -> String? {
        guard active[job.id]?.mustRender == true, let progress = try? progress(of: job) else { return nil }
        let frames = Array(zip(progress.done.suffix(progress.ends.count), progress.ends).suffix(13))
        func middle(_ frames: some Collection<(TimeEstimate.Frame, Date)>) -> Double {
            frames.map(\.0.seconds).sorted()[frames.count / 2]
        }
        let (before, slow) = (frames.dropLast(3), frames.suffix(3))
        // What began long before the first slow frame isn't the reason. The frame before that can have been under way.
        guard before.count >= 3, middle(slow) > 1.25 * middle(before), let first = before.last,
            let firstSlow = slow.first
        else { return nil }
        func fits(_ since: Date?) -> Bool {
            since.map { $0 > first.1.addingTimeInterval(-first.0.seconds) && $0 < firstSlow.1 } ?? false
        }
        if let other = outside.first, fits(outsideSince) {
            return "Frames take longer while \(other), started outside Bullpen, uses the GPU"
        }
        let beside = active.filter {
            $0.key != job.id && $0.value.mustRender && fits($0.value.renderingSince)
        }
        if let name = beside.keys.min().flatMap({ try? store.job($0) })?.request.name {
            return "Frames take longer while \(name) runs beside it"
        }
        return isHot && fits(hotSince) ? "Frames take longer while the Mac is hot" : nil
    }

    /// When each job should be done, as far as anybody can know. The scheduler runs through the queue as it is now.
    ///
    /// A long queue takes a moment, and clients ask all the time. So it is worked out once after each decision, and not
    /// while the queue waits for it.
    public func finishPlan() async throws -> FinishPlan {
        if let plan, plan.decision == decisions { return await plan.task.value }
        let ask = try planned()
        let task = Task.detached(priority: .utility) { ask?.plan() ?? FinishPlan() }
        plan = (decisions, task)
        return await task.value
    }

    /// Whether resuming would change anything.
    func canResume(_ job: JobRecord) -> Bool {
        job.state == .paused || job.state == .stopping || job.state.hasEnded || blocked[job.id] != nil
            || job.placement == .byHand(.hold)
            // It is being tried again after a problem, or some of its frames failed for good and would get another try.
            || lastReason[job.id] != nil || (try? store.frames(of: job.id, .failed)) != nil
    }

    /// Every client has a desk of its own, and all of them share the queue. Returns false while another answer is under way.
    func beginAnswer(_ request: Int) -> Bool { answering.insert(request).inserted }
    func endAnswer(_ request: Int) { answering.remove(request) }

    /// What another place for a job would change, by comparing two runs of the scheduler. Clients ask all the time, so it
    /// is worked out once after each decision.
    func effect(of placement: Placement, on job: JobID) async throws -> ChangeRequest.Effect {
        if effects.decision != decisions { effects = (decisions, [:]) }
        let (decision, key) = (decisions, "\(job) \(placement)")
        if let known = effects.known[key] { return known }
        let found = try await workOutEffect(of: placement, on: job)
        if decision == decisions { effects.known[key] = found }
        return found
    }

    private func workOutEffect(of placement: Placement, on job: JobID) async throws -> ChangeRequest.Effect {
        let now = try await finishPlan()
        let ask = try planned(moving: (job, placement))
        let then = await Task.detached(priority: .utility) { ask?.plan() ?? FinishPlan() }.value
        func finish(_ plan: FinishPlan, _ id: JobID) -> ChangeRequest.Effect.Finish? {
            plan.finish[id].map { .init(earliest: $0.lowerBound, latest: $0.upperBound) }
        }
        let changes = try store.queue().compactMap { other -> ChangeRequest.Effect.Change? in
            let (before, after) = (finish(now, other.id), finish(then, other.id))
            // Less than a minute is nothing anybody would decide by.
            let isMoved =
                switch (before, after) {
                case (let before?, let after?): abs(after.latest.timeIntervalSince(before.latest)) >= 60
                case (nil, nil): false
                default: true
                }
            guard other.id == job || isMoved else { return nil }
            return .init(job: other.id, name: other.request.name, finishNow: before, finishThen: after)
        }
        // Only the scheduler knows whether they fit beside each other.
        let pauses = ask.flatMap { Scheduler.decide($0.snapshot).breaks.first { $0.value == job }?.key }
        return .init(
            pauses: pauses, changes: changes.filter { $0.job == job } + changes.filter { $0.job != job })
    }

    /// Where a job would stand if it were added now. Nothing is saved.
    func preview(_ request: JobRecord.Request, at placement: Placement) async throws -> PreviewAsk.Answer {
        if lastReading == nil { await decide() }
        // Behind every other one, the way a new job is.
        let id = JobID(Int.max)
        var job = JobRecord(
            id: id, request: request, state: .waiting, placement: placement, placedAt: clock(),
            addedAt: clock(),
            isApproved: false)
        try past(like: job)?(&job)
        defer { progress[id] = nil }
        var answer = PreviewAsk.Answer(name: request.name, freeDiskBytes: freeSpace(request.folder))
        answer.folder = request.folder
        if let size = sizeLeft(job, .init(done: 0)) {
            (answer.sizeBytes, answer.bytesPerFrame) = (size.left, size.each)
        }
        guard let ask = try planned(adding: job, evenOnHold: true) else { return answer }
        // The plan is about later. This is about now, with whatever keeps jobs from starting.
        var snapshot = ask.snapshot
        snapshot.mac.hold = hold
        let decision = Scheduler.decide(snapshot)
        let rendering = active.filter { $0.value.mustRender }.keys.sorted().filter {
            !decision.line.contains($0)
        }
        answer.line = (rendering + decision.line.filter { !rendering.contains($0) }).map {
            $0 == id ? nil : $0
        }
        answer.startsNow = decision.start.contains(id)
        answer.pauses = decision.breaks.first { $0.value == id }?.key
        answer.reason = decision.waiting[id]?.sentence { other in
            (try? store.job(other))?.request.name ?? "job \(other)"
        }
        // How long most of these last, nobody knows.
        guard try planned(adding: job) != nil else { return answer }
        let plan = await Task.detached(priority: .utility) { ask.plan() }.value
        answer.finish = plan.finish[id].map { .init(earliest: $0.lowerBound, latest: $0.upperBound) }
        return answer
    }

    /// How much of what is left waits for the background.
    private func laterPart(_ job: JobRecord, at placement: Placement, over: FrameSet) -> Double? {
        // A place that somebody chooses now is for the rest already.
        if placement != job.placement, isAtRest(job) { return nil }
        guard job.request.restInBackground == true, placement != .byHand(.hold), let frames = job.frames
        else {
            return nil
        }
        let left = frames.subtracting(over)
        guard left.count > 0 else { return nil }
        return Double(left.subtracting(job.order(of: frames).early).count) / Double(left.count)
    }

    /// All that the plan is made from. Working it out takes a moment, and needs nothing else.
    private struct Planned: Sendable {
        var snapshot: QueueSnapshot
        var work: [JobID: FinishPlan.Work]
        var left: [FinishPlan.LeftOver]
        var hours: FinishPlan.Hours?
        func plan() -> FinishPlan { FinishPlan(snapshot, work, leftOver: left, hours: hours) }
    }

    /// The queue as it is now, ready to be planned. Nil while nobody can know anything.
    ///
    /// - Parameters:
    ///   - move: A job that stands somewhere else than it does, to see what that would change.
    ///   - new: A job that isn't in the queue, to see what it would change there.
    ///   - evenOnHold: Also while nothing can start. Then only the order in it means something.
    private func planned(
        moving move: (job: JobID, to: Placement)? = nil, adding new: JobRecord? = nil,
        evenOnHold: Bool = false
    ) throws -> Planned? {
        guard let reading = lastReading else { return nil }
        let now = clock()
        var start = now
        switch hold {
        case .recoveringFromGPUReset(let until): start = max(start, until)
        case nil: break
        // Nobody knows for how long.
        default: guard evenOnHold else { return nil }
        }
        let queue = try store.queue() + (new.map { [$0] } ?? [])
        var facts = queue.compactMap { self.facts(for: $0, reading, now: now) }
        var limits = limits
        if isOneAtATime {
            limits.graphicsJobs = 1
            for index in facts.indices { facts[index].workload = .gpu }
        }
        if let move, let index = facts.firstIndex(where: { $0.id == move.job }) {
            (facts[index].placement, facts[index].placedAt) = (move.to, now)
        }
        let stray = countSteps(&facts)
        var (work, left): ([JobID: FinishPlan.Work], [FinishPlan.LeftOver]) = ([:], [])
        for job in queue {
            let rest = timeLeft(job).map { $0.leastSeconds...max($0.leastSeconds, $0.mostSeconds) }
            if let program = leftOver[job.id], !program.isStandingStill {
                left.append(
                    .init(id: job.id, rest: rest, usesGPU: isOneAtATime || job.request.workload == .gpu))
                continue
            }
            // It stops for somebody to look at its test frames.
            let needsSomebody = job.request.testFrames != nil && !job.isApproved
            let progress = try? progress(of: job)
            let count = job.frames.map { $0.subtracting(progress?.over ?? FrameSet()).count } ?? 1
            // Before the first one is finished, all frames count as alike.
            let frame =
                job.isWhole
                ? nil
                : progress?.done.last?.seconds ?? job.findings.pastSecondsPerFrame
                    ?? rest.map { ($0.lowerBound + $0.upperBound) / 2 / Double(max(1, count)) }
            work[job.id] = .init(
                rest: needsSomebody ? nil : rest, frame: frame,
                untilFrameEnd: untilFrameEnd(job, usual: frame),
                began: active[job.id]?.began,
                leaves: job.state == .paused ? .pauses : job.state == .stopping ? .ends : nil,
                laterPart: laterPart(
                    job, at: move.flatMap { $0.job == job.id ? $0.to : nil } ?? job.placement,
                    over: progress?.over ?? FrameSet()))
        }
        let snapshot = QueueSnapshot(
            now: start,
            mac: MacState(
                totalMemory: reading.totalMemory, freeMemory: reading.freeMemory,
                outsideGraphicsJobs: reading.outsideGPUJobs.count + stray + left.count(where: \.usesGPU)),
            limits: limits, order: settings.order, jobs: facts,
            standingStill: Set(queue.map(\.id)).subtracting(facts.map(\.id)),
            fromBefore: programsFromBefore(reading).filter { program in left.contains { $0.id == program.job }
            })
        let hours = settings.hours.map { hours in
            FinishPlan.Hours(
                longRender: Settings.longRender, contains: { hours.contains($0) },
                nextChange: { hours.nextChange(after: $0) })
        }
        return Planned(snapshot: snapshot, work: work, left: left, hours: hours)
    }

    /// Seconds until the frame that is rendering should be done.
    private func untilFrameEnd(_ job: JobRecord, usual: Double?) -> Double? {
        guard let current = active[job.id]?.performance?.current else { return nil }
        let elapsed = max(0, clock().timeIntervalSince(current.began))
        if let done = current.samplesDone, let all = current.samples, done * 5 >= all, done > 0 {
            return elapsed * Double(all - done) / Double(done)
        }
        return usual.map { max(0, $0 - elapsed) }
    }

    /// Hidden until there is something real to go by.
    private func timeLeft(_ job: JobRecord) -> TimeLeft? {
        guard !job.request.isTurn || job.request.expectedSeconds != nil else { return nil }
        if let estimate = estimate(job) {
            var left = TimeLeft(
                leastSeconds: estimate.least.rounded(), mostSeconds: estimate.most.rounded(),
                basedOn: .recentFrames)
            left.slowdown = slowdown(job)
            return left
        }
        let left = (try? progress(of: job)).flatMap { progress in
            job.frames.map { Double($0.subtracting(progress.over).count) }
        }
        // What a whole job takes, less the time it has run. Once that is used up, nobody knows any more.
        let begun =
            active[job.id].map { one in
                one.rendered + (one.renderingSince.map { clock().timeIntervalSince($0) } ?? 0)
            }
            // A script from before a restart has run since then.
            ?? (leftOver[job.id] == nil ? nil : job.startedAt.map { clock().timeIntervalSince($0) }) ?? 0
        func rest(_ least: Double, _ most: Double, _ basis: TimeLeft.Basis) -> TimeLeft? {
            guard most > begun else { return nil }
            return TimeLeft(
                leastSeconds: max(0, least - begun).rounded(), mostSeconds: (most - begun).rounded(),
                basedOn: basis)
        }
        if let left, let past = job.findings.pastSecondsPerFrame {
            return TimeLeft(
                leastSeconds: (past * left * 0.85).rounded(), mostSeconds: (past * left * 1.15).rounded(),
                basedOn: .pastRender)
        }
        if let past = job.findings.pastSeconds { return rest(past * 0.85, past * 1.15, .pastRender) }
        return job.request.expectedSeconds.flatMap { rest($0, $0, .submitter) }
    }

    public func line(of id: JobID) -> Int? { line.firstIndex(of: id) }
    public func current(_ id: JobID) -> JobRun.Current? { active[id]?.performance?.current }
}

/// The program a job started last. The job writes it down from wherever it is, and the queue reads it.
final class LastProgram: Sendable {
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
        !request.isTurn
            && (request.frameCommand != nil || request.plugin != nil
                || (try? BlenderCommand(request.command)) != nil)
    }
    /// The end of a sentence, if nothing can happen between two frames of this job.
    var whyNoPause: String? {
        if isWhole { return "it runs as one piece" }
        return request.isTurn && findings.offersPauses != true
            ? "its script hasn't offered a pause so far" : nil
    }
    /// A command that runs from start to end in one piece.
    var isWhole: Bool { !request.isTurn && !canSplit }
}
