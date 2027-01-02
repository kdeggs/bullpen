import BullpenCore
import BullpenMac
import Foundation

/// Graphics steps of scripts that run inside a job, in the place it holds. The steps of one job run one at a time.
///
/// A running step is on record with its job, and counts until its program is gone, whatever happens to the job, to the
/// connection or to the service.
struct Steps {
    struct Running: Hashable, Sendable, Codable {
        /// The `bullpen turn` that asked for it.
        var caller: ProcessIdentity
        /// The script, or whoever asked while the script hasn't started yet.
        var program: ProcessIdentity
    }
    struct Waiting {
        let key: UUID
        let caller: ProcessIdentity
        /// The programs it runs in. One of them may be a running step of the same job, which waits for this one.
        let ancestors: Set<ProcessIdentity>
        let since: Date
        let answer: CheckedContinuation<Engine.StepAnswer, Never>
    }

    private(set) var running: [JobID: [Running]] = [:]
    private(set) var waiting: [JobID: [Waiting]] = [:]
    /// Jobs whose running step stands still at a checkpoint, so it doesn't use the graphics chip.
    private(set) var resting: Set<JobID> = []
    /// Who an earlier service let start, and may not have heard it.
    private var unheard: Set<ProcessIdentity> = []

    var isEmpty: Bool { running.isEmpty && waiting.isEmpty }
    /// Everybody who shows that a step still runs: its program, and the `bullpen turn` around it, which may still have to
    /// stop what that program left behind.
    var programs: Set<ProcessIdentity> { Set(running.values.joined().flatMap { [$0.program, $0.caller] }) }

    mutating func wait(_ step: Waiting, for job: JobID) { waiting[job, default: []].append(step) }

    /// The next one that may run as far as the other steps of its job are concerned.
    private func next(of job: JobID) -> Int? {
        waiting[job]?.firstIndex { step in
            (running[job] ?? []).allSatisfy {
                step.ancestors.contains($0.caller) || step.ancestors.contains($0.program)
            }
        }
    }

    /// Since when a step of this job waits for the graphics chip alone.
    func wish(of job: JobID) -> Date? { next(of: job).map { waiting[job]![$0].since } }

    /// Returns the one that may run now. Put it on record before you answer it.
    mutating func startNext(of job: JobID) -> Waiting? {
        guard let index = next(of: job) else { return nil }
        let step = waiting[job]!.remove(at: index)
        if waiting[job]!.isEmpty { waiting[job] = nil }
        running[job, default: []].append(Running(caller: step.caller, program: step.caller))
        return step
    }

    /// Whether a step runs that this program isn't part of.
    func hasOthers(besides ancestors: Set<ProcessIdentity>, in job: JobID) -> Bool {
        (running[job] ?? []).contains { !ancestors.contains($0.caller) && !ancestors.contains($0.program) }
    }
    mutating func rest(_ job: JobID, _ isResting: Bool) {
        if isResting, running[job] != nil { resting.insert(job) } else { resting.remove(job) }
    }

    /// Notes which program a running step is.
    mutating func runs(_ step: Running, in job: JobID) {
        unheard.remove(step.caller)
        if let index = running[job]?.firstIndex(where: {
            $0.caller == step.caller || $0.program == step.program
        }) {
            running[job]![index] = step
        } else {
            running[job, default: []].append(step)
        }
    }

    mutating func restore(_ steps: [Running], of job: JobID) {
        if !steps.isEmpty { running[job] = steps }
        unheard.formUnion(steps.filter { $0.caller == $0.program }.map(\.caller))
    }

    /// Who asks again never heard that it may run, so nothing runs in that place. Returns the jobs that had it.
    mutating func askedAgain(_ caller: ProcessIdentity) -> [JobID] {
        guard unheard.remove(caller) != nil else { return [] }
        return end { $0.caller == caller && $0.program == caller }
    }

    /// Returns the jobs that had any of them.
    mutating func end(_ gone: (Running) -> Bool) -> [JobID] {
        var changed: [JobID] = []
        for (job, steps) in running {
            let left = steps.filter { !gone($0) }
            guard left.count < steps.count else { continue }
            running[job] = left.isEmpty ? nil : left
            if left.isEmpty { resting.remove(job) }
            changed.append(job)
        }
        return changed
    }

    /// Whoever waited for it has left.
    mutating func leave(_ key: UUID) {
        for (job, steps) in waiting {
            guard let index = steps.firstIndex(where: { $0.key == key }) else { continue }
            waiting[job]!.remove(at: index).answer.resume(returning: .cancelled)
            if waiting[job]!.isEmpty { waiting[job] = nil }
        }
    }

    mutating func answerWaiting(of job: JobID, _ answer: Engine.StepAnswer) {
        for step in waiting.removeValue(forKey: job) ?? [] { step.answer.resume(returning: answer) }
    }
}

extension Engine {
    public enum StepAnswer: Sendable {
        case mayRun
        /// The job holds no place that this could use, so it has to get in line itself.
        case needsOwnTurn
        case cancelled
    }

    /// The program that a job runs in, also while it stands still between two frames.
    public func holder(of id: JobID) -> ProcessIdentity? {
        active[id]?.program.identity ?? leftOver[id]?.program ?? turnCaller(id)
    }

    /// Whether a job has its place right now, and isn't on a break.
    func hasPlace(_ id: JobID) -> Bool { active[id]?.mustRender ?? (leftOver[id]?.isStandingStill == false) }

    /// Between two frames of a script. Returns whether it may go on, or `nil` if it has no turn.
    ///
    /// - Parameter ancestors: The programs that whoever asks runs in. The script can be a step inside the job.
    public func checkpoint(_ id: JobID, from ancestors: Set<ProcessIdentity> = []) async throws -> Bool? {
        let turn = turnRun(id)
        guard turn != nil || isTurnFromBefore(id), let job = try store.job(id) else { return nil }
        // One that is over may still be on record from before a restart.
        if turn == nil, steps.hasOthers(besides: ancestors, in: id) { await decide() }
        // While another step renders, a break would free nothing.
        if steps.hasOthers(besides: ancestors, in: id) { return job.state != .cancelled }
        if job.findings.offersPauses != true {
            _ = try? store.change(id) { $0.findings.offersPauses = true }
            await decide()
        }
        defer { steps.rest(id, false) }
        guard let turn else { return try await checkpointFromBefore(id) }
        steps.rest(id, true)
        return await turn.checkpoint()
    }

    /// Answers when a step inside a job may run. Whoever calls this has checked that the step belongs to that job.
    ///
    /// Processor steps run beside whatever else the job does.
    public func step(
        _ key: UUID, of id: JobID, caller: ProcessIdentity, ancestors: Set<ProcessIdentity>,
        workload: Workload
    ) async throws -> StepAnswer {
        guard let job = try store.job(id), holder(of: id) != nil else { return .needsOwnTurn }
        if job.state == .cancelled { return .cancelled }
        guard workload == .gpu else { return .mayRun }
        for id in steps.askedAgain(caller) { record(id) }
        return await withCheckedContinuation { answer in
            steps.wait(
                .init(key: key, caller: caller, ancestors: ancestors, since: clock(), answer: answer), for: id
            )
            Task { await decide() }
        }
    }

    /// Notes which program a running step is, also after the service restarted.
    public func stepRuns(of id: JobID, caller: ProcessIdentity, program: ProcessIdentity) async {
        steps.runs(.init(caller: caller, program: program), in: id)
        record(id)
        await decide()
    }

    /// Whoever waited for this step has left.
    public func leaveStep(_ key: UUID) { steps.leave(key) }

    /// The program of a step is gone.
    public func stepEnded(_ program: ProcessIdentity) async {
        for id in steps.end({ $0.program == program }) { record(id) }
        await decide()
    }

    /// The program that a step of this caller runs.
    public func stepProgram(of caller: ProcessIdentity) -> ProcessIdentity? {
        steps.running.values.joined().first { $0.caller == caller }?.program
    }

    /// So that the next service knows about them.
    func record(_ id: JobID) {
        let running = steps.running[id]
        _ = try? store.change(id) { $0.findings.steps = running }
    }

    /// Lets the next step of a job run that has the graphics chip.
    func startSteps(of id: JobID) {
        while let step = steps.startNext(of: id) {
            record(id)
            step.answer.resume(returning: .mayRun)
        }
    }
}
