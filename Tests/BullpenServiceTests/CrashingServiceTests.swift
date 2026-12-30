import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

/// Services that crash at any moment, one after the other, and what the scripts around them see.
private final class Night: Sendable {
    struct State {
        var life: ServiceLife?
        var number = 0
        var lives: [ServiceLife] = []
        var renders = 0
        var most = 0
        var problems: [String] = []
        /// Jobs that somebody paused and nobody has resumed since, with how often they were resumed.
        var paused: Set<JobID> = []
        var resumes: [JobID: Int] = [:]
        var cancelled: Set<JobID> = []
    }
    let state = Shared(State())
    private let settings: Settings

    init(_ settings: Settings, isInUse: Bool) throws {
        self.settings = settings
        let first = try ServiceLife(settings)
        if isInUse { first.mac.state.withLock { $0.idle = 0 } }
        state.withLock {
            $0.life = first
            $0.lives = [first]
        }
    }

    func crash(for time: Duration) async throws {
        let old = state.withLock { state in
            defer { state.life = nil }
            state.number += 1
            return state.life!
        }
        try await Task.sleep(for: time)
        let new = try ServiceLife(after: old, settings)
        // What scripts did meanwhile is only known now. The Mac knows it all the time, so a new service does, too.
        state.withLock {
            let running = old.mac.state.withLock { $0.stillRunning }
            new.mac.state.withLock { $0.stillRunning = running }
            $0.life = new
            $0.lives.append(new)
        }
    }

    /// Asks the service of this moment, and hears nothing if it crashes before it has answered.
    func ask<Answer: Sendable>(_ work: @escaping @Sendable (ServiceLife) async throws -> Answer) async throws
        -> Answer?
    {
        var asked = state.withLock { ($0.life, $0.number) }
        while asked.0 == nil {
            try await Task.sleep(for: .microseconds(300))
            asked = state.withLock { ($0.life, $0.number) }
        }
        let (life, number) = (asked.0!, asked.1)
        let answer = Shared<Result<Answer, any Error>?>(nil)
        Task {
            do {
                let said = try await work(life)
                answer.withLock { $0 = .success(said) }
            } catch { answer.withLock { $0 = .failure(error) } }
        }
        while true {
            let said = answer.withLock { $0 }
            guard state.withLock({ $0.number }) == number else { return nil }
            if let said { return try said.get() }
            try await Task.sleep(for: .microseconds(300))
        }
    }
    /// The same, and again after every crash.
    func insist<Answer: Sendable>(_ work: @escaping @Sendable (ServiceLife) async throws -> Answer)
        async throws -> Answer
    {
        while true { if let answer = try await ask(work) { return answer } }
    }

    func runs(_ program: ProcessIdentity, _ isRunning: Bool) {
        state.withLock { state in
            for life in state.lives {
                life.mac.state.withLock {
                    if isRunning { $0.stillRunning.insert(program) } else { $0.stillRunning.remove(program) }
                }
            }
        }
    }
    func render(for time: Duration) async {
        state.withLock {
            $0.renders += 1
            $0.most = max($0.most, $0.renders)
        }
        try? await Task.sleep(for: time)
        state.withLock { $0.renders -= 1 }
    }
    func isCancelled(_ job: JobID) -> Bool { state.withLock { $0.cancelled.contains(job) } }
    func problem(_ text: String) { state.withLock { $0.problems.append(text) } }

    /// Between two frames, as `bullpen checkpoint` asks.
    func checkpoint(_ job: JobID, from programs: Set<ProcessIdentity>) async throws -> Bool {
        let before = state.withLock { ($0.paused.contains(job), $0.resumes[job] ?? 0) }
        let mayGoOn = try await insist { try await $0.engine.checkpoint(job, from: programs) }
        let after = state.withLock { ($0.paused.contains(job), $0.resumes[job] ?? 0) }
        if mayGoOn == true, before == (true, after.1), after.0 {
            problem("\(job) went on while it was paused")
        }
        if mayGoOn != true, !isCancelled(job) { problem("\(job) lost its turn at a checkpoint") }
        return mayGoOn ?? false
    }
}

@Suite("A service that keeps crashing", .timeLimit(.minutes(5)))
struct CrashingServiceTests {
    /// `BULLPEN_NIGHTS` asks for more of everything that is random.
    private static let seeds: ClosedRange<Int> = {
        let nights = ProcessInfo.processInfo.environment["BULLPEN_NIGHTS"].flatMap { Int($0) } ?? 0
        return 1...max(8, nights / 40)
    }()

    @Test(
        "Whenever the service crashes, one script renders at a time, a paused one stands still, and all of them end",
        arguments: seeds)
    func night(_ seed: Int) async throws {
        var dice = Dice(state: UInt64(seed))
        let night = try Night(Settings(), isInUse: seed % 4 == 1)
        defer { for life in night.state.withLock({ $0.lives }) { life.remove() } }
        let looking = Task {
            while !Task.isCancelled {
                await night.state.withLock { $0.life }?.engine.decide()
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { looking.cancel() }

        let left = Shared(6)
        for number in 1...6 {
            var own = Dice(state: dice.next())
            let workload: Workload = seed % 2 == 0 && Bool.random(using: &own) ? .cpu : .gpu
            Task {
                do { try await script(Int32(number * 100), workload, &own, night) } catch {
                    night.problem("\(number) failed: \(error)")
                }
                left.withLock { $0 -= 1 }
            }
        }
        for _ in 0..<25 where left.withLock({ $0 }) > 0 {
            try await Task.sleep(for: .milliseconds(Int.random(in: 10..<120, using: &dice)))
            try await night.crash(for: .milliseconds([0, 1, 15].randomElement(using: &dice)!))
        }
        for _ in 0..<1500 where left.withLock({ $0 }) > 0 { try await Task.sleep(for: .milliseconds(20)) }
        let end = night.state.withLock { $0 }
        #expect(left.withLock { $0 } == 0, "seed \(seed): somebody still waits")
        #expect(end.most == 1 && end.problems.isEmpty, "seed \(seed): \(end.most) at a time, \(end.problems)")
    }

    /// What `bullpen turn` does with a script of a few frames, and a person who changes their mind about it.
    private func script(_ pid: Int32, _ workload: Workload, _ dice: inout Dice, _ night: Night) async throws {
        func nap(_ range: Range<Int>) -> Duration { .milliseconds(Int.random(in: range, using: &dice)) }
        let (caller, program) = (ServiceLife.program(pid), ServiceLife.program(pid + 1))
        let request = ServiceLife.request(pid, workload, memory: [1, 1, 60].randomElement(using: &dice)!)
        let placement = [Placement.automatic, .first, .byHand(.next), .background].randomElement(
            using: &dice)!
        try await Task.sleep(for: nap(0..<30))
        night.runs(caller, true)
        var granted: JobID?
        while granted == nil {
            // Its turn is over with the service that crashed, so it asks for another one.
            granted = try await night.ask { life in
                let (job, turn) = try await life.engine.turn(request, placement: placement, caller: caller)
                return await turn.itsTurn() ? job : nil
            }?.flatMap { $0 }
        }
        let job = granted!
        night.runs(program, true)
        _ = try await night.ask { try await $0.engine.scriptStarted(job, program) }

        let wishes = (0..<Int.random(in: 0..<4, using: &dice)).map { _ in (nap(5..<35), nap(5..<60)) }
        let isCancelled = Int.random(in: 0..<5, using: &dice) == 0
        let person = Task {
            for (before, pause) in wishes {
                try await Task.sleep(for: before)
                let isPaused = try? await night.insist { life in
                    guard try life.state(job)?.hasEnded == false else { return false }
                    try await life.engine.pause(job)
                    return try life.state(job) == .paused
                }
                if isPaused == true { night.state.withLock { _ = $0.paused.insert(job) } }
                try await Task.sleep(for: pause)
                night.state.withLock {
                    $0.paused.remove(job)
                    $0.resumes[job, default: 0] += 1
                }
                try await night.insist { life in
                    if try life.state(job)?.hasEnded == false { try await life.engine.resume(job) }
                }
            }
            guard isCancelled else { return }
            night.state.withLock { _ = $0.cancelled.insert(job) }
            try await night.insist { life in
                if try life.state(job)?.hasEnded == false { try await life.engine.cancel(job) }
            }
        }

        for frame in 0..<Int32.random(in: 4..<12, using: &dice) {
            var inside: Set = [program, caller]
            let step = ServiceLife.program(pid + 10 + frame)
            if workload == .cpu {
                night.runs(step, true)
                var answer: Engine.StepAnswer?
                while answer == nil {
                    answer = try await night.ask {
                        try await $0.engine.step(
                            UUID(), of: job, caller: step, ancestors: [program], workload: .gpu)
                    }
                }
                guard case .mayRun = answer! else {
                    if !night.isCancelled(job) { night.problem("\(job) lost its turn before a step") }
                    night.runs(step, false)
                    break
                }
                try await night.insist { await $0.engine.stepRuns(of: job, caller: step, program: step) }
                inside.insert(step)
            }
            await night.render(for: nap(1..<7))
            let mayGoOn = try await night.checkpoint(job, from: inside)
            if workload == .cpu {
                if mayGoOn { await night.render(for: nap(1..<7)) }
                night.runs(step, false)
                _ = try await night.ask { await $0.engine.stepEnded(step) }
            }
            if !mayGoOn { break }
        }
        let gone = ContinuousClock.now
        night.runs(program, false)
        try await night.insist { await $0.engine.endTurn(job, .finished) }
        // A service waits 5 seconds to hear how a script ended. On a busy Mac, this can be too late.
        let isLate = ContinuousClock.now - gone > .seconds(4)
        _ = await person.result
        for _ in 0..<500 {
            if try await night.insist({ try $0.state(job)?.hasEnded }) == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let end = try await night.insist { try $0.state(job) }
        if end != .finished, !(isLate && end == .failed), !night.isCancelled(job) {
            night.problem("\(job) is \(end?.rawValue ?? "gone") and not completed")
        }
        night.runs(caller, false)
    }
}
