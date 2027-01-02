import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

/// Scripts that ask for the GPU from inside a job.
@Suite("Steps inside a job", .timeLimit(.minutes(1)))
struct StepsTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private let store: Store
    private let mac = PretendMac()

    init() throws { store = try Store(folder: home) }

    private func engine(_ settings: Settings = Settings()) throws -> Engine {
        try Engine(store: store, mac: mac, settings: settings) { _ in
            throw NeverHappened(what: "only turns here")
        }
    }
    private func program(_ pid: Int32) -> ProcessIdentity { .init(pid: pid, startedAt: 1) }
    private func start(_ pid: Int32) { mac.state.withLock { _ = $0.stillRunning.insert(program(pid)) } }
    private func end(_ pid: Int32, _ engine: Engine) async {
        mac.state.withLock { _ = $0.stillRunning.remove(program(pid)) }
        await engine.stepEnded(program(pid))
    }

    private func turn(
        _ engine: Engine, _ pid: Int32, _ workload: Workload, memory: Int64 = 1,
        _ placement: Placement = .automatic
    ) async throws -> (JobID, TurnRun) {
        try await engine.turn(
            .init(
                name: "\(pid)", command: ["./\(pid).sh"], directory: "/", environment: [:],
                sender: Sender(name: "Script"),
                workload: workload, memoryBytes: memory << 30, expectedSeconds: nil, waitsFor: [],
                allowPauses: true,
                isTurn: true), placement: placement, caller: program(pid))
    }
    private func step(
        _ engine: Engine, _ id: JobID, _ pid: Int32, in others: [Int32] = [], _ workload: Workload = .gpu,
        key: UUID = UUID()
    ) async throws -> Engine.StepAnswer {
        start(pid)
        return try await engine.step(
            key, of: id, caller: program(pid), ancestors: Set(others.map(program)), workload: workload)
    }
    /// Asks in the background. The value says what the answer was, once there is one.
    private func asking(_ engine: Engine, _ id: JobID, _ pid: Int32, key: UUID = UUID()) async throws
        -> Shared<Engine.StepAnswer?>
    {
        let answer = Shared<Engine.StepAnswer?>(nil)
        Task {
            let said = try await step(engine, id, pid, key: key)
            answer.withLock { $0 = said }
        }
        try await settle()
        return answer
    }
    private func state(_ id: JobID) throws -> JobRecord.State? { try store.job(id)?.state }

    @Test("GPU steps of one job run one at a time, and a step inside a step doesn't wait for it")
    func oneAtATime() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let engine = try engine()
        let (id, turn) = try await turn(engine, 1, .gpu)
        #expect(await turn.itsTurn())
        #expect(try await step(engine, id, 10) == .mayRun)
        let second = try await asking(engine, id, 11)
        #expect(try await step(engine, id, 12, in: [10]) == .mayRun, "waiting would never end")
        #expect(try await step(engine, id, 13, .cpu) == .mayRun)
        await end(10, engine)
        try await settle()
        #expect(second.withLock { $0 } == nil, "the one inside the first still runs")
        await end(12, engine)
        try await waitUntil("the second runs") { second.withLock { $0 } == .mayRun }
        let third = Shared(UUID())
        let left = try await asking(engine, id, 14, key: third.withLock { $0 })
        await engine.leaveStep(third.withLock { $0 })
        try await waitUntil("it knows") { left.withLock { $0 } == .cancelled }
        await engine.endTurn(id, .finished)
    }

    @Test("A GPU step inside a CPU job waits for the GPU, holds it, and takes turns with the jobs in line")
    func lending() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let engine = try engine()
        let (id, outer) = try await turn(engine, 1, .cpu)
        #expect(await outer.itsTurn())
        let (render, first) = try await turn(engine, 2, .gpu)
        #expect(await first.itsTurn())
        let answer = try await asking(engine, id, 10)
        let (next, last) = try await turn(engine, 3, .gpu)
        let parallel = try await asking(engine, id, 11)
        #expect(answer.withLock { $0 } == nil, "the render uses it")
        await engine.endTurn(render, .finished)
        try await waitUntil("the step runs") { answer.withLock { $0 } == .mayRun }
        #expect(try state(next) == .waiting)
        #expect(await engine.usingTheGPU().0.map(\.job) == [id])
        await end(10, engine)
        #expect(await last.itsTurn())
        #expect(parallel.withLock { $0 } == nil, "that job has waited longer than the other step")
        await engine.endTurn(next, .finished)
        try await waitUntil("the other step runs") { parallel.withLock { $0 } == .mayRun }
        await end(11, engine)
        await engine.endTurn(id, .finished)
        try await waitUntil("it is over") { try state(id) == .finished }
        #expect(try await step(engine, id, 10) == .needsOwnTurn)
    }

    @Test("While somebody uses the Mac and one job may run, its GPU step still runs, whoever waits")
    func oneJobAtATime() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        mac.state.withLock { $0.idle = 0 }
        let engine = try engine()
        let (id, outer) = try await turn(engine, 1, .cpu)
        #expect(await outer.itsTurn())
        let (urgent, _) = try await turn(engine, 2, .gpu, .first)
        #expect(try await step(engine, id, 10) == .mayRun)
        #expect(try state(urgent) == .waiting)
        await end(10, engine)
        await engine.endTurn(id, .finished)
        await engine.endTurn(urgent, .finished)
    }

    @Test(
        "A step that still runs keeps the GPU, although its job was cancelled or has ended",
        arguments: [true, false])
    func outlasting(_ isCancelled: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let engine = try engine()
        let (id, outer) = try await turn(engine, 1, .cpu)
        #expect(await outer.itsTurn())
        #expect(try await step(engine, id, 10) == .mayRun)
        let waiting = try await asking(engine, id, 11)
        let (next, last) = try await turn(engine, 2, .gpu)
        if isCancelled {
            try await engine.cancel(id)
            try await waitUntil("the waiting one hears it") { waiting.withLock { $0 } == .cancelled }
        }
        await engine.endTurn(id, .finished)
        try await settle()
        #expect(try state(next) == .waiting)
        #expect(await engine.usingTheGPU().0.map(\.job) == [id])
        await end(10, engine)
        #expect(await last.itsTurn())
        await engine.endTurn(next, .finished)
    }

    @Test("After a restart, a step that still runs keeps the GPU from everybody", arguments: [true, false])
    func restart(_ isNamed: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        start(1)
        let old = try engine()
        let (id, outer) = try await turn(old, 1, .cpu)
        #expect(await outer.itsTurn())
        #expect(try await step(old, id, 10) == .mayRun)
        if isNamed {
            start(20)
            await old.stepRuns(of: id, caller: program(10), program: program(20))
        }
        let new = try engine()
        let (next, last) = try await turn(new, 2, .gpu)
        let second = try await asking(new, id, 11)
        #expect(try state(next) == .waiting && second.withLock { $0 } == nil)
        // The program that asked connects again, and that changes nothing.
        await new.stepRuns(of: id, caller: program(10), program: program(isNamed ? 20 : 10))
        try await settle()
        #expect(try state(next) == .waiting && second.withLock { $0 } == nil)
        // Nobody says that it ended. The Mac shows it.
        if isNamed {
            mac.state.withLock { _ = $0.stillRunning.remove(program(20)) }
            await new.decide()
            try await settle()
            #expect(try state(next) == .waiting, "the one that asked may still be cleaning up")
        }
        mac.state.withLock { _ = $0.stillRunning.remove(program(10)) }
        await new.decide()
        #expect(await last.itsTurn())
        #expect(second.withLock { $0 } == nil)
        await new.endTurn(next, .finished)
        try await waitUntil("the second runs") { second.withLock { $0 } == .mayRun }
    }

    @Test(
        "At a checkpoint inside a step, the job gives the GPU away and gets it back",
        arguments: [Workload.cpu, .gpu], [true, false])
    func checkpoint(_ workload: Workload, _ isPausedByHand: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let engine = try engine()
        let (id, outer) = try await turn(engine, 1, workload)
        #expect(await outer.itsTurn())
        #expect(try await step(engine, id, 10) == .mayRun)
        #expect(try await engine.checkpoint(id, from: [program(10)]) == true, "nobody needs the place")
        let (next, urgent) = try await turn(engine, 2, .gpu, isPausedByHand ? .automatic : .first)
        if isPausedByHand { try await engine.pause(id) }
        let back = Shared(false)
        Task {
            _ = try await engine.checkpoint(id, from: [program(10)])
            back.withLock { $0 = true }
        }
        #expect(await urgent.itsTurn())
        try await settle()
        #expect(!back.withLock { $0 }, "a CPU job must not go on with the GPU either")
        if isPausedByHand { try await engine.resume(id) }
        await engine.endTurn(next, .finished)
        try await waitUntil("it goes on") { back.withLock { $0 } }
        let (last, other) = try await turn(engine, 3, .gpu)
        try await settle()
        #expect(try state(last) == .waiting, "the step renders again")
        await end(10, engine)
        await engine.endTurn(id, .finished)
        #expect(await other.itsTurn())
        await engine.endTurn(last, .finished)
    }

    @Test("While another step of the job renders, a checkpoint goes straight on")
    func checkpointBesideStep() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let engine = try engine()
        let (id, outer) = try await turn(engine, 1, .gpu)
        #expect(await outer.itsTurn())
        #expect(try await engine.checkpoint(id) == true)
        #expect(try await step(engine, id, 10) == .mayRun)
        let (next, _) = try await turn(engine, 2, .gpu, .first)
        #expect(try await engine.checkpoint(id, from: [program(77)]) == true)
        #expect(try state(next) == .waiting)
        await end(10, engine)
        await engine.endTurn(id, .finished)
        await engine.endTurn(next, .finished)
    }

    @Test("A job knows which ones have to end before it, and what outlasted its job isn't from outside")
    func ahead() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let engine = try engine()
        let (id, outer) = try await turn(engine, 1, .cpu)
        #expect(await outer.itsTurn())
        #expect(try await step(engine, id, 10) == .mayRun)
        let (next, _) = try await turn(engine, 2, .gpu)
        let (last, _) = try await turn(engine, 3, .gpu, .byHand(.after(next)))
        func report(_ id: JobID) async throws -> JobReport {
            try await engine.report(try #require(try store.job(id)), isDetailed: true) { _ in "" }
        }
        #expect(try await report(last).behind == [id, next])
        await engine.endTurn(id, .finished)
        try await settle()
        #expect(try await report(next).reason == "Queued behind 1")
        await end(10, engine)
        await engine.endTurn(next, .finished)
        await engine.endTurn(last, .finished)
    }

    @Test(
        "A job waits for the one that runs only if that one has the memory, and not because somebody is there"
    )
    func aheadByMemory() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        mac.state.withLock { ($0.free, $0.idle, $0.memory) = (20 << 30, 1000, 4 << 30) }
        let engine = try engine()
        let (id, outer) = try await turn(engine, 1, .cpu, memory: 4)
        #expect(await outer.itsTurn())
        await engine.decide()
        // Of the 20 GB, 8 stay free. The one that runs has 4 more.
        let (fits, _) = try await turn(engine, 2, .cpu, memory: 14, .byHand(.next))
        func ahead(of id: JobID) async throws -> [JobID]? {
            try await engine.report(try #require(try store.job(id)), isDetailed: true) { _ in "" }.behind
        }
        #expect(try await ahead(of: fits) == [id])
        await engine.endTurn(fits, .finished)
        let (large, _) = try await turn(engine, 3, .cpu, memory: 40)
        #expect(try await ahead(of: large) == nil, "another program has to give up memory first")
        await engine.endTurn(large, .finished)

        mac.state.withLock { ($0.free, $0.idle) = (100 << 30, 10) }
        await engine.decide()
        let (beside, _) = try await turn(engine, 4, .gpu)
        #expect(try await engine.state(of: #require(try store.job(beside))).reason == "Queued behind 1")
        #expect(try await ahead(of: beside) == nil, "it starts once the Mac is idle")
        for one in [id, beside] { await engine.endTurn(one, .finished) }
    }

    @Test(
        "Whatever scripts do inside their jobs, the GPU is used once at a time and nobody waits forever",
        arguments: 0..<12)
    func anything(_ seed: UInt64) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        var random = Seeded(seed: seed)
        let most = seed % 3 == 0 ? 2 : 1
        var settings = Settings()
        settings.limits.graphicsJobs = most
        if seed % 4 == 1 { mac.state.withLock { $0.idle = 0 } }
        let engine = try engine(settings)
        let use = Shared((now: 0, most: 0))
        @Sendable func render(_ time: Int) async {
            use.withLock {
                $0.now += 1
                $0.most = max($0.most, $0.now)
            }
            try? await Task.sleep(for: .milliseconds(time))
            use.withLock { $0.now -= 1 }
        }
        let ticking = Task {
            while !Task.isCancelled {
                await engine.decide()
                try await Task.sleep(for: .milliseconds(15))
            }
        }
        defer { ticking.cancel() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<14 {
                let pid = Int32(100 * (number + 1))
                let workload = random.next(3) == 0 ? Workload.gpu : .cpu
                let placement = [
                    Placement.automatic, .automatic, .automatic, .first, .byHand(.next), .background,
                ][
                    random.next(6)]
                let memory = Int64([1, 1, 1, 60, 90][random.next(5)])
                let steps = 1 + random.next(4)
                let isParallel = random.next(2) == 0
                let isCancelled = random.next(5) == 0
                let hasCheckpoints = random.next(2) == 0
                let isPaused = hasCheckpoints && random.next(3) == 0
                let times = (0..<8).map { _ in 1 + random.next(6) }
                group.addTask {
                    try await Task.sleep(for: .milliseconds(times[0] * 4))
                    start(pid)
                    let (id, turn) = try await turn(engine, pid, workload, memory: memory, placement)
                    guard await turn.itsTurn() else { return }
                    @Sendable func one(_ index: Int) async throws {
                        let step = pid + Int32(index) + 1
                        guard try await self.step(engine, id, step) == .mayRun else {
                            return await end(step, engine)
                        }
                        await render(times[index + 1])
                        if hasCheckpoints, try await engine.checkpoint(id, from: [program(step)]) == true {
                            await render(times[index + 2])
                        }
                        await end(step, engine)
                    }
                    if isCancelled {
                        Task {
                            try await Task.sleep(for: .milliseconds(times[7]))
                            try await engine.cancel(id)
                        }
                    }
                    if isPaused {
                        Task {
                            try await Task.sleep(for: .milliseconds(times[6]))
                            // Refused unless it has offered a pause.
                            try? await engine.pause(id)
                            try await Task.sleep(for: .milliseconds(times[5] * 3))
                            try await engine.resume(id)
                        }
                    }
                    try await withThrowingTaskGroup(of: Void.self) { inner in
                        for index in 0..<steps {
                            if isParallel {
                                inner.addTask { try await one(index) }
                            } else {
                                try await one(index)
                            }
                        }
                        try await inner.waitForAll()
                    }
                    await engine.endTurn(id, .finished)
                }
            }
            try await group.waitForAll()
        }
        #expect(use.withLock { $0.most } <= most)
        try await waitUntil("everything is over") { await !engine.isBusy }
    }
}

private struct Seeded {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next(_ limit: Int) -> Int {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Int(state >> 33) % limit
    }
}
