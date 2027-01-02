import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import SQLite3
import Testing

@testable import BullpenService

@Suite("Making room for an update", .timeLimit(.minutes(1)))
struct UpdateTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private let store: Store
    private let mac = PretendMac()
    private let counter = Counter()
    private let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
    private let made = Shared([String: PretendJob]())

    init() throws { store = try Store(folder: home) }
    private func remove() { try? FileManager.default.removeItem(at: home) }

    private func engine() throws -> Engine {
        let clock: @Sendable () -> Date = { [time] in time.withLock { $0 } }
        return try Engine(store: store, mac: mac, clock: clock) { [counter, made, home] job in
            if job.isWhole {
                // It runs until the test lets it end.
                return CommandRun(
                    .init(
                        command: ["/bin/sh", "-c", "until [ -f done ]; do sleep 0.05; done"],
                        directory: home.path, environment: ["PATH": "/bin:/usr/bin"], log: "/dev/null"))
            }
            let one = PretendJob(job.request.name, frames: 9, isHeld: true, counter: counter)
            made.withLock { $0[job.request.name] = one }
            return one
        }
    }
    private func request(_ name: String, _ change: (inout JobRecord.Request) -> Void = { _ in })
        -> JobRecord.Request
    {
        var request = JobRecord.Request(
            name: name, command: ["blender", "-b", "\(name).blend", "-a"], directory: "/", environment: [:],
            sender: Sender(name: "Script"), folder: "/out", frames: FrameSet(1...9), workload: .cpu,
            memoryBytes: 1 << 30, expectedSeconds: 7200, waitsFor: [], allowPauses: true)
        change(&request)
        return request
    }
    private func running(_ name: String) async throws -> PretendJob {
        try await waitUntil("\(name) runs") { made.withLock { $0[name] } != nil }
        let job = made.withLock { $0[name]! }
        await job.frameBegins()
        return job
    }

    @Test("An update gives the GPU to the job that it waits for, and nobody else")
    func stepOfWaitingJob() async throws {
        defer { remove() }
        let engine = try engine()
        let export = try await engine.add(
            request("export") { ($0.command, $0.frames) = (["./export.sh"], nil) })
        try await waitUntil("the export runs") { try store.job(export.id)?.findings.program != nil }
        #expect(await engine.prepareUpdate().map(\.id) == [export.id])
        let next = try await engine.add(request("next") { $0.workload = .gpu })
        let program = ProcessIdentity(pid: 7, startedAt: 1)
        mac.state.withLock { _ = $0.stillRunning.insert(program) }
        // Without the GPU it would never end, and the update would wait for it just as long.
        let answer = Shared<Engine.StepAnswer?>(nil)
        let asking = Task {
            let said = try await engine.step(
                UUID(), of: export.id, caller: program, ancestors: [], workload: .gpu)
            answer.withLock { $0 = said }
        }
        defer { asking.cancel() }
        try await waitUntil("its step has the GPU") { answer.withLock { $0 } == .mayRun }
        #expect(await engine.state(of: next).reason == "Waiting while Bullpen updates")
        FileManager.default.createFile(atPath: home.appending(path: "done").path, contents: nil)
        try await waitUntil("nothing is left") { await engine.prepareUpdate().isEmpty }
        await engine.endUpdate()
    }

    @Test("Renders pause after their frame, commands in one piece run to the end, and nothing new starts")
    func waits() async throws {
        defer { remove() }
        let engine = try engine()
        let render = try await engine.add(request("render"))
        let export = try await engine.add(
            request("export") { ($0.command, $0.frames) = (["./export.sh"], nil) })
        let frames = try await running("render")
        try await waitUntil("the export runs") { try store.job(export.id)?.findings.program != nil }
        #expect(await engine.prepareUpdate().map(\.id) == [render.id, export.id])
        let next = try await engine.add(request("next"))
        #expect(await engine.state(of: next).reason == "Waiting while Bullpen updates")
        #expect(await engine.isKeptAwake)

        await frames.finishFrame()
        try await waitUntil("only the export is left") {
            await engine.prepareUpdate().map(\.id) == [export.id]
        }
        #expect(try store.job(render.id)?.state == .rendering, "the next service goes on with it")
        FileManager.default.createFile(atPath: home.appending(path: "done").path, contents: nil)
        try await waitUntil("nothing is left") { await engine.prepareUpdate().isEmpty }
        #expect(try store.job(export.id)?.state == .finished)

        await engine.endUpdate()
        await frames.frameBegins()
        _ = try await running("next")
        for id in [render.id, next.id] { try await engine.cancel(id) }
    }

    @Test("If nobody asks any more, the queue goes on by itself")
    func calledOff() async throws {
        defer { remove() }
        let engine = try engine()
        _ = await engine.prepareUpdate()
        let job = try await engine.add(request("shot"))
        time.withLock { $0 += 14 }
        await engine.decide()
        #expect(await engine.isKeptAwake, "a Mac that falls asleep now would stop the queue")
        #expect(await engine.state(of: job).state == .waiting)
        time.withLock { $0 += 2 }
        await engine.decide()
        _ = try await running("shot")
        try await engine.cancel(job.id)
    }

    @Test("While a version is on trial nothing starts, whatever others ask")
    func trial() async throws {
        defer { remove() }
        let engine = try engine()
        await engine.setOnTrial(true)
        let job = try await engine.add(request("shot"))
        _ = await engine.prepareUpdate()
        await engine.endUpdate()
        time.withLock { $0 += 60 }
        await engine.decide()
        #expect(await engine.state(of: job).reason == "Waiting while Bullpen updates")
        await engine.setOnTrial(false)
        _ = try await running("shot")
        try await engine.cancel(job.id)
    }

    @Test("A command that has ended counts until that is written down")
    func unwrittenEnd() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await engine.add(request("export") { ($0.command, $0.frames) = (["./export.sh"], nil) })
        try await waitUntil("it runs") { try store.job(job.id)?.findings.program != nil }
        var file: OpaquePointer?
        #expect(sqlite3_open(home.appending(path: "bullpen.sqlite").path, &file) == SQLITE_OK)
        defer { sqlite3_close(file) }
        let refuse = "CREATE TRIGGER refuse BEFORE UPDATE ON job BEGIN SELECT RAISE(ABORT, 'no'); END"
        #expect(sqlite3_exec(file, refuse, nil, nil, nil) == SQLITE_OK)
        FileManager.default.createFile(atPath: home.appending(path: "done").path, contents: nil)
        try await waitUntil("it has ended") { await !engine.active.keys.contains(job.id) }
        #expect(await engine.prepareUpdate().map(\.id) == [job.id])
        #expect(sqlite3_exec(file, "DROP TRIGGER refuse", nil, nil, nil) == SQLITE_OK)
        #expect(await engine.prepareUpdate().isEmpty)
        #expect(try store.job(job.id)?.state == .finished)
    }

    @Test("The script of a turn goes on through an update, also at a checkpoint")
    func turns() async throws {
        defer { remove() }
        let engine = try engine()
        let (job, turn) = try await engine.turn(
            request("script") { ($0.isTurn, $0.frames, $0.folder) = (true, nil, nil) }, caller: nil)
        #expect(await turn.itsTurn())
        #expect(await engine.prepareUpdate().isEmpty)
        #expect(try await engine.checkpoint(job) == true)
        await engine.endTurn(job, .finished)
    }
}
