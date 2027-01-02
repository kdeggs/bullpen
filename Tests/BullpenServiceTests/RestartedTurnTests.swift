import BullpenCore
import BullpenMac
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

/// One service with its own queue file. The next one starts from a copy of that file as it is at this moment, so this
/// one may be in the middle of anything, like a service that is killed.
struct ServiceLife: Sendable {
    let folder: URL
    let store: Store
    let engine: Engine
    let mac = PretendMac()

    init(after old: ServiceLife? = nil, _ settings: Settings = Settings()) throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        if let old {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appending(path: "bullpen.sqlite").path
            try Database(path: old.folder.appending(path: "bullpen.sqlite").path).run("VACUUM INTO '\(copy)'")
            mac.state.withLock { $0 = old.mac.state.withLock { $0 } }
        }
        store = try Store(folder: folder)
        engine = try Engine(store: store, mac: mac, settings: settings) { _ in
            throw NeverHappened(what: "only turns here")
        }
    }
    func remove() { try? FileManager.default.removeItem(at: folder) }

    func state(_ id: JobID) throws -> JobRecord.State? { try store.job(id)?.state }

    static func program(_ pid: Int32) -> ProcessIdentity { .init(pid: pid, startedAt: 1) }
    static func request(_ pid: Int32, _ workload: Workload = .gpu, memory: Int64 = 1) -> JobRecord.Request {
        .init(
            name: "\(pid)", command: ["./\(pid).sh"], directory: "/", environment: [:],
            sender: Sender(name: "Script"), workload: workload, memoryBytes: memory << 30,
            expectedSeconds: nil, waitsFor: [], allowPauses: true, isTurn: true)
    }

    /// A script that asks for a turn, and runs until the test says otherwise.
    func turn(
        _ pid: Int32, _ workload: Workload = .gpu, memory: Int64 = 1, placement: Placement = .automatic
    ) async throws -> (JobID, TurnRun) {
        mac.state.withLock { _ = $0.stillRunning.insert(Self.program(pid)) }
        return try await engine.turn(
            Self.request(pid, workload, memory: memory), placement: placement, caller: Self.program(pid))
    }

    /// Asks between two frames, in the background. The value says what the answer was, once there is one.
    func checkpoint(_ id: JobID) async throws -> Shared<Bool?> {
        let answer = Shared<Bool?>(nil)
        Task { [engine] in
            guard let said = try? await engine.checkpoint(id) else { return }
            answer.withLock { $0 = said }
        }
        try await settle()
        return answer
    }

    /// Two wishes that arrive together, so that the second is there before the task of the job has moved.
    func together(
        _ first: @escaping @Sendable (isolated Engine) async throws -> Void,
        _ second: @escaping @Sendable (isolated Engine) async throws -> Void
    ) async throws {
        try await engine.inOneGo(first, second)
    }
}

extension Engine {
    fileprivate func inOneGo(
        _ first: @Sendable (isolated Engine) async throws -> Void,
        _ second: @Sendable (isolated Engine) async throws -> Void
    ) async throws {
        try await first(self)
        try await second(self)
    }
}

private func hasAnswer(_ answer: Shared<Bool?>) -> Bool { answer.withLock { $0 } != nil }

/// Scripts with a turn, while the service restarts around them.
@Suite("Turns across a restart", .timeLimit(.minutes(1)))
struct RestartedTurnTests {
    private let old: ServiceLife

    init() throws { old = try ServiceLife() }

    /// A script that stands still at its checkpoint, for a job that goes first or because somebody paused it.
    private func standing(isPausedByHand: Bool) async throws -> JobID {
        let (id, run) = try await old.turn(1)
        #expect(await run.itsTurn())
        #expect(try await old.engine.checkpoint(id) == true, "nobody needs the place")
        let answer: Shared<Bool?>
        if isPausedByHand {
            try await old.engine.pause(id)
            answer = try await old.checkpoint(id)
            try await waitUntil("it is paused") {
                await old.engine.state(of: try #require(try old.store.job(id))).state == .paused
            }
        } else {
            let (urgent, _) = try await old.turn(2, placement: .first)
            answer = try await old.checkpoint(id)
            try await waitUntil("the other one runs") { try old.state(urgent) == .rendering }
        }
        #expect(!hasAnswer(answer))
        return id
    }

    @Test("A script on a break for another job waits for its place again, also after a restart")
    func onBreak() async throws {
        defer { old.remove() }
        let id = try await standing(isPausedByHand: false)
        let urgent = JobID(id.number + 1)

        let new = try ServiceLife(after: old)
        defer { new.remove() }
        await new.engine.decide()
        let answer = try await new.checkpoint(id)
        #expect(!hasAnswer(answer), "the other script still renders")
        #expect(await new.engine.usingTheGPU().0.map(\.job) == [urgent])
        await new.engine.endTurn(urgent, .finished)
        try await waitUntil("it goes on") { answer.withLock { $0 } == true }
        #expect(try new.state(id) == .rendering)

        // From here on it has its place, whatever happens to the service.
        let (next, _) = try await new.turn(3)
        try await settle()
        #expect(try new.state(next) == .waiting)
        #expect(try await new.engine.checkpoint(id) == true)
        let third = try ServiceLife(after: new)
        defer { third.remove() }
        let (last, _) = try await third.turn(4, placement: .first)
        try await settle()
        #expect(try third.state(id) == .rendering && third.state(last) == .waiting)
        await third.engine.endTurn(id, .finished)
        try await waitUntil("the next one runs") { try third.state(last) == .rendering }
        #expect(try third.state(id) == .finished)
    }

    @Test(
        "A script that went on after a break or a pause has its place, also after a restart",
        arguments: [true, false])
    func wentOn(_ isPausedByHand: Bool) async throws {
        defer { old.remove() }
        let id = try await standing(isPausedByHand: isPausedByHand)
        if isPausedByHand {
            try await old.engine.resume(id)
        } else {
            await old.engine.endTurn(JobID(id.number + 1), .finished)
        }
        try await waitUntil("it is on record") { try old.store.job(id)?.findings.standsStill == nil }
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        let (next, _) = try await new.turn(3)
        try await settle()
        #expect(try new.state(id) == .rendering && new.state(next) == .waiting)
        #expect(try await new.engine.checkpoint(id) == true)
    }

    @Test(
        "A script that somebody paused stays paused after a restart, until it is resumed or cancelled",
        arguments: [true, false])
    func pausedByHand(_ isResumed: Bool) async throws {
        defer { old.remove() }
        let id = try await standing(isPausedByHand: true)
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        await new.engine.decide()
        #expect(try new.state(id) == .paused)
        let answer = try await new.checkpoint(id)
        let (other, run) = try await new.turn(2)
        #expect(await run.itsTurn(), "a paused script uses nothing")
        #expect(!hasAnswer(answer))
        guard isResumed else {
            await new.engine.endTurn(other, .finished)
            try await new.engine.cancel(id)
            try await waitUntil("it hears that") { answer.withLock { $0 } == false }
            #expect(try new.state(id) == .cancelled)
            // It may use the Mac until it has really ended.
            let (next, _) = try await new.turn(3)
            try await settle()
            #expect(try new.state(next) == .waiting)
            await new.engine.endTurn(id, .failed("It was cancelled"))
            try await waitUntil("the next one runs") { try new.state(next) == .rendering }
            #expect(try new.state(id) == .cancelled)
            return
        }
        try await new.engine.resume(id)
        try await settle()
        #expect(try new.state(id) == .waiting && !hasAnswer(answer), "the other one has the place")
        await new.engine.endTurn(other, .finished)
        try await waitUntil("it goes on") { answer.withLock { $0 } == true }
        #expect(try new.state(id) == .rendering)
    }

    @Test(
        "A pause that arrives together with a resume, or with the end of a break, counts",
        arguments: [true, false])
    func pausedAgain(_ isPausedByHand: Bool) async throws {
        defer { old.remove() }
        let id = try await standing(isPausedByHand: isPausedByHand)
        let urgent = JobID(id.number + 1)
        try await old.together(
            { if isPausedByHand { try await $0.resume(id) } else { await $0.endTurn(urgent, .finished) } },
            { try await $0.pause(id) })
        try await settle()
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        await new.engine.decide()
        let answer = try await new.checkpoint(id)
        #expect(try new.state(id) == .paused && !hasAnswer(answer))
        try await new.engine.resume(id)
        try await waitUntil("it goes on") { answer.withLock { $0 } == true }
    }

    @Test("A pause that was asked for before a restart begins at the next checkpoint after it")
    func pauseUnderway() async throws {
        defer { old.remove() }
        let (id, first) = try await old.turn(1)
        #expect(await first.itsTurn())
        #expect(try await old.engine.checkpoint(id) == true)
        try await old.engine.pause(id)

        let new = try ServiceLife(after: old)
        defer { new.remove() }
        let (other, run) = try await new.turn(2)
        try await settle()
        #expect(try new.state(other) == .waiting, "the script is still on its frame")
        let report = try await new.engine.report(try #require(try new.store.job(id))) { _ in "" }
        #expect(report.state == .rendering && report.reason == "Pausing after this frame")
        let answer = try await new.checkpoint(id)
        #expect(await run.itsTurn())
        #expect(try new.state(id) == .paused && !hasAnswer(answer))
        // That pause is on record for the service after it, too.
        let third = try ServiceLife(after: new)
        defer { third.remove() }
        await third.engine.decide()
        #expect(await third.engine.usingTheGPU().0.map(\.job) == [other])
        #expect(!hasAnswer(try await third.checkpoint(id)))

        await new.engine.endTurn(other, .finished)
        try await new.engine.resume(id)
        try await waitUntil("it goes on") { answer.withLock { $0 } == true }
        try await new.engine.pause(id)
        try await new.engine.resume(id)
        #expect(try new.state(id) == .rendering)
        #expect(try await new.engine.checkpoint(id) == true, "it changed its mind in time")
    }

    @Test("A script that was to stop after its frame is told so by the next service")
    func stopping() async throws {
        defer { old.remove() }
        let (id, run) = try await old.turn(1)
        #expect(await run.itsTurn())
        #expect(try await old.engine.checkpoint(id) == true)
        try await old.engine.stop(id)
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        await new.engine.decide()
        #expect(try await new.engine.checkpoint(id) == false)
        #expect(try new.state(id) == .cancelled)
    }

    @Test("After a restart, the memory that a script has yet to take is still kept free for it")
    func memory() async throws {
        defer { old.remove() }
        // 100 GB are free, and it uses next to nothing so far.
        let (script, run) = try await old.turn(1, memory: 80)
        #expect(await run.itsTurn())
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        let (small, first) = try await new.turn(2, .cpu, memory: 5)
        #expect(await first.itsTurn(), "there is room for both")
        await new.engine.endTurn(small, .finished)
        let (large, second) = try await new.turn(3, .cpu, memory: 20)
        try await settle()
        #expect(try new.state(large) == .waiting)
        let waiting = try #require(try new.store.job(large))
        let reason = try #require(await new.engine.state(of: waiting).reason)
        #expect(reason.hasPrefix("Waiting for 20 GB of memory"), "\(reason)")
        // It keeps being measured, for the next time it runs.
        new.mac.state.withLock { $0.memory = 90 << 30 }
        await new.engine.decide()
        #expect(try new.store.job(script)?.findings.memoryBytes == 90 << 30)

        new.mac.state.withLock { _ = $0.stillRunning.remove(ServiceLife.program(1)) }
        await new.engine.endTurn(script, .finished)
        await new.engine.decide()
        #expect(await second.itsTurn())
    }

    @Test("A script that ended while it stood still holds up nobody", arguments: [true, false])
    func gone(_ isPausedByHand: Bool) async throws {
        defer { old.remove() }
        let id = try await standing(isPausedByHand: isPausedByHand)
        // As after a restart of the Mac, when no program of the old session is left.
        try old.store.change(id) { $0.findings.program?.session = "before" }
        old.mac.state.withLock { $0.stillRunning = [] }
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        await new.engine.decide()
        #expect(try new.state(id) == .failed)
        let (next, _) = try await new.turn(3)
        if isPausedByHand { try await waitUntil("the next one runs") { try new.state(next) == .rendering } }
    }

    @Test("A script that wasn't seen for a moment still gets its place back")
    func missedOnce() async throws {
        defer { old.remove() }
        let id = try await standing(isPausedByHand: true)
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        new.mac.state.withLock { $0.stillRunning = [] }
        await new.engine.decide()
        try await new.engine.resume(id)
        #expect(try new.state(id) == .waiting)
        new.mac.state.withLock { $0.stillRunning = [ServiceLife.program(1)] }
        let answer = try await new.checkpoint(id)
        try await waitUntil("it goes on") {
            await new.engine.decide()
            return answer.withLock { $0 } == true
        }
    }

    @Test("A paused script goes on although it holds most of the memory itself", arguments: [true, false])
    func ownMemory(_ isRestarted: Bool) async throws {
        defer { old.remove() }
        old.mac.state.withLock { $0.memory = 60 << 30 }
        let id = try await standing(isPausedByHand: true)
        #expect(try old.store.job(id)?.findings.memoryBytes == 60 << 30)
        old.mac.state.withLock { $0.free = 20 << 30 }
        let life = isRestarted ? try ServiceLife(after: old) : old
        defer { life.remove() }
        try await life.engine.resume(id)
        try await waitUntil("it has its place") { try life.state(id) == .rendering }
    }

    @Test("Nobody gets the place of a script before it is on record that the script stands still")
    func unwritten() async throws {
        defer { old.remove() }
        let (id, run) = try await old.turn(1)
        #expect(await run.itsTurn())
        #expect(try await old.engine.checkpoint(id) == true)
        let (urgent, _) = try await old.turn(2, placement: .first)
        let file = try Database(path: old.folder.appending(path: "bullpen.sqlite").path)
        try file.run("BEGIN IMMEDIATE")
        let answer = try await old.checkpoint(id)
        // Longer than the queue file waits for a lock.
        try await Task.sleep(for: .seconds(6))
        try file.run("ROLLBACK")
        try await waitUntil("the other one runs") {
            try await Task.sleep(for: .milliseconds(20))
            await old.engine.decide()
            return try old.state(urgent) == .rendering
        }
        #expect(try old.store.job(id)?.findings.standsStill == true && !hasAnswer(answer))
    }

    @Test("While a script stands still, no step of it starts, also after a restart")
    func stepWhilePaused() async throws {
        defer { old.remove() }
        let (id, run) = try await old.turn(1, .cpu)
        #expect(await run.itsTurn())
        #expect(try await old.engine.checkpoint(id) == true)
        try await old.engine.pause(id)
        _ = try await old.checkpoint(id)
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        let step = ServiceLife.program(10)
        new.mac.state.withLock { _ = $0.stillRunning.insert(step) }
        let answer = Shared<Engine.StepAnswer?>(nil)
        Task {
            let said = try? await new.engine.step(
                UUID(), of: id, caller: step, ancestors: [ServiceLife.program(1)], workload: .gpu)
            answer.withLock { $0 = said }
        }
        try await settle()
        await new.engine.decide()
        #expect(answer.withLock { $0 } == nil)
        try await new.engine.resume(id)
        try await waitUntil("the step runs") {
            await new.engine.decide()
            return answer.withLock { $0 } == .mayRun
        }
    }

    @Test("A script that never heard that it may start asks again, and isn't held up by itself")
    func lostGrant() async throws {
        defer { old.remove() }
        let (id, run) = try await old.turn(1)
        #expect(await run.itsTurn())
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        let (again, second) = try await new.turn(1)
        #expect(await second.itsTurn())
        #expect(try new.state(id) == .cancelled && new.state(again) == .rendering)
    }

    @Test(
        "A program that asks for a second turn keeps its first one, also after a restart",
        arguments: [true, false])
    func secondTurn(_ isNamedBefore: Bool) async throws {
        defer { old.remove() }
        let (id, run) = try await old.turn(1)
        #expect(await run.itsTurn())
        let script = ServiceLife.program(isNamedBefore ? 1 : 5)
        old.mac.state.withLock { _ = $0.stillRunning.insert(script) }
        if isNamedBefore { try await old.engine.scriptStarted(id, script) }
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        if !isNamedBefore { try await new.engine.scriptStarted(id, script) }
        let (second, _) = try await new.turn(1)
        try await settle()
        #expect(try new.state(id) == .rendering && new.state(second) == .waiting)
        // The script counts, and not the program that asked for its turn.
        new.mac.state.withLock { _ = $0.stillRunning.remove(ServiceLife.program(isNamedBefore ? 9 : 1)) }
        await new.engine.decide()
        #expect(try new.state(second) == .waiting)
        await new.engine.endTurn(id, .finished)
        try await waitUntil("the second runs") { try new.state(second) == .rendering }
    }

    @Test("A step that ended while the service was away doesn't delay a pause")
    func endedMeanwhile() async throws {
        defer { old.remove() }
        let (id, run) = try await old.turn(1)
        #expect(await run.itsTurn())
        let (step, outer) = (ServiceLife.program(10), ServiceLife.program(1))
        old.mac.state.withLock { _ = $0.stillRunning.insert(step) }
        let answer = try await old.engine.step(
            UUID(), of: id, caller: step, ancestors: [outer], workload: .gpu)
        #expect(answer == .mayRun)
        #expect(try await old.engine.checkpoint(id, from: [step]) == true)
        try await old.engine.pause(id)
        old.mac.state.withLock { _ = $0.stillRunning.remove(step) }
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        #expect(!hasAnswer(try await new.checkpoint(id)))
        #expect(try new.state(id) == .paused)
    }

    @Test("A step keeps the GPU until it is on record that its script stands still")
    func stepUnwritten() async throws {
        defer { old.remove() }
        let (id, run) = try await old.turn(1, .cpu)
        #expect(await run.itsTurn())
        let (step, outer) = (ServiceLife.program(10), ServiceLife.program(1))
        old.mac.state.withLock { _ = $0.stillRunning.insert(step) }
        let answer = try await old.engine.step(
            UUID(), of: id, caller: step, ancestors: [outer], workload: .gpu)
        #expect(answer == .mayRun)
        #expect(try await old.engine.checkpoint(id, from: [step]) == true)
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        await new.engine.stepRuns(of: id, caller: step, program: step)
        let (other, _) = try await new.turn(2)
        try await settle()
        try await new.engine.pause(id)
        let file = try Database(path: new.folder.appending(path: "bullpen.sqlite").path)
        try file.run("BEGIN IMMEDIATE")
        let engine = new.engine
        let asking = Task { try await engine.checkpoint(id, from: [step]) }
        // A little longer than the queue file waits for a lock, and less than until the next try.
        try await Task.sleep(for: .milliseconds(5300))
        try file.run("ROLLBACK")
        await new.engine.decide()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try new.state(other) == .waiting || new.store.job(id)?.findings.standsStill == true)
        try await new.engine.resume(id)
        await new.engine.endTurn(other, .finished)
        #expect(try await asking.value == true)
    }

    @Test("A step that never heard that it may run asks again, and isn't held up by itself")
    func lostStep() async throws {
        defer { old.remove() }
        let (id, run) = try await old.turn(1, .cpu)
        #expect(await run.itsTurn())
        let (step, outer) = (ServiceLife.program(10), ServiceLife.program(1))
        old.mac.state.withLock { _ = $0.stillRunning.insert(step) }
        func ask(_ life: ServiceLife) async throws -> Engine.StepAnswer {
            try await life.engine.step(UUID(), of: id, caller: step, ancestors: [outer], workload: .gpu)
        }
        #expect(try await ask(old) == .mayRun)
        let new = try ServiceLife(after: old)
        defer { new.remove() }
        #expect(try await ask(new) == .mayRun)
        await new.engine.stepEnded(step)
        let (next, _) = try await new.turn(2)
        try await waitUntil("nothing of it is left") { try new.state(next) == .rendering }
    }
}
