import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import Synchronization
import Testing

@testable import BullpenService

@Suite("The queue at work", .timeLimit(.minutes(1)))
struct EngineTests {
    private let home: URL
    private let store: Store
    private let mac = PretendMac()
    private let counter = Counter()
    private let made = Shared([String: PretendJob]())

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        store = try Store(folder: home)
    }

    private func remove() { try? FileManager.default.removeItem(at: home) }

    private func engine(held: Bool = false, clock: @escaping @Sendable () -> Date = { Date() }) throws
        -> Engine
    {
        try Engine(store: store, mac: mac, clock: clock) { [counter, made] job in
            let performance = PretendJob(
                job.request.name, frames: job.request.frames?.count ?? 1, isHeld: held, counter: counter)
            made.withLock { $0[job.request.name] = performance }
            return performance
        }
    }

    private func request(
        _ name: String, frames: String = "1-3", _ change: (inout JobRecord.Request) -> Void = { _ in }
    ) throws -> JobRecord.Request {
        var request = JobRecord.Request(
            name: name, command: ["blender", "-b", "shot.blend", "-a"], directory: "/", environment: [:],
            sender: Sender(name: "Script"),
            frames: try FrameSet(parsing: frames), workload: .gpu, memoryBytes: 1 << 30,
            expectedSeconds: 7200,
            waitsFor: [], allowPauses: true)
        change(&request)
        return request
    }

    private func performance(_ name: String) async throws -> PretendJob {
        for _ in 0..<2000 {
            if let job = made.withLock({ $0[name] }) { return job }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw NeverHappened(what: "\(name) never started")
    }

    private func state(_ id: JobID, _ engine: Engine) async throws -> JobReport.State {
        await engine.state(of: try #require(try store.job(id))).state
    }

    @Test("A job whose plug-in is gone waits and says so, and starts as soon as it is back")
    func missingPlugin() async throws {
        defer { remove() }
        let place = home.appending(path: "plugins/Sample")
        let workshop = try Workshop(
            home: BullpenHome(environment: ["BULLPEN_HOME": home.path]), store: store, environment: [:])
        let engine = try Engine(store: store, mac: mac) { try workshop.stage($0) }
        let job = try await engine.add(
            request("shot") {
                ($0.command, $0.plugin, $0.folder) = (["sampler"], "Sample", home.path + "/out")
                $0.environment = ["PATH": "/usr/bin:/bin"]
            })
        let sentence = "The plug-in Sample isn't installed. This job continues once it is added again"
        try await waitUntil("it waits") {
            await engine.state(of: try #require(try store.job(job.id))).reason == sentence
        }
        #expect(try store.job(job.id)?.state == .waiting)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let driver =
            #"echo '{"event":"ready"}' >&4; while read -r ask <&3; do case $ask in *quit*) exit;; esac; echo '{"event":"failed","message":"Enough"}' >&4; done"#
        try JSONSerialization.data(withJSONObject: [
            "format": 1, "name": "Sample", "version": "1", "programs": ["sampler"],
            "driver": ["/bin/sh", "-c", driver],
        ]).write(to: place.appending(path: "plugin.json"))
        await engine.lookAgain(at: [job.id])
        try await waitUntil("its driver answers") {
            try store.events(of: job.id, after: 0).contains { $0.text.contains("Frame 1 failed: Enough") }
        }
        try await engine.cancel(job.id)
        try await waitUntil("it is over") { await engine.withPrograms().isEmpty }
    }

    @Test("100 jobs submitted at the same moment never go over the GPU limit, and all finish")
    func hundredAtOnce() async throws {
        defer { remove() }
        let engine = try engine()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 1...100 {
                let request = try request("job \(number)", frames: "1-2")
                group.addTask { _ = try await engine.add(request) }
            }
            try await group.waitForAll()
        }
        try await waitUntil("everything finished") { try store.queue().isEmpty }
        #expect(counter.most == 1)
        #expect(try store.history(limit: 200).filter { $0.state == .finished }.count == 100)
    }

    @Test("A render started outside Bullpen holds the queue, and the reason says so")
    func outsideRender() async throws {
        defer { remove() }
        mac.state.withLock { $0.outside = ["Blender"] }
        let engine = try engine()
        let job = try await engine.add(try request("shot"))
        #expect(try await state(job.id, engine) == .waiting)
        #expect(await engine.state(of: job).reason == "Waiting for a render started outside Bullpen")
        mac.state.withLock { $0.outside = [] }
        await engine.decide()
        try await waitUntil("it finished") { try store.job(job.id)?.state == .finished }
    }

    @Test("Nothing starts while the Mac can't be read")
    func unreadableMac() async throws {
        defer { remove() }
        struct Blind: MacReader {
            func read(ours: Set<ProcessIdentity>, leftOver: Set<ProcessIdentity>) async -> MacReading? { nil }
            func freeSpace(at folder: String) -> Int64? { nil }
        }
        let engine = try Engine(store: store, mac: Blind()) { _ in throw NeverHappened(what: "it started") }
        let job = try await engine.add(try request("shot"))
        #expect(try store.job(job.id)?.state == .waiting)
    }

    @Test("Run first goes between two frames, and the long render resumes with the same program")
    func runFirst() async throws {
        defer { remove() }
        let engine = try engine(held: true)
        let long = try await engine.add(try request("long"))
        let longJob = try await performance("long")
        await longJob.finishFrame()
        await longJob.frameBegins()
        let urgent = try await engine.add(try request("urgent", frames: "1"), placement: .first)
        #expect(made.withLock { $0["urgent"] } == nil, "it must not start in the middle of a frame")
        await longJob.finishFrame()
        let urgentJob = try await performance("urgent")
        #expect(try await state(long.id, engine) == .pausedForJob)
        #expect(try await state(urgent.id, engine) == .rendering)
        #expect(await longJob.closed == 0)
        await urgentJob.finishFrame()
        try await waitUntil("the long one goes on") { try await state(long.id, engine) == .rendering }
        await longJob.finishFrame()
        try await waitUntil("both finished") { try store.queue().isEmpty }
        #expect(counter.order == ["long", "urgent", "long"])
        #expect(counter.most == 1)
    }

    @Test("A job that is stopped on a break says that no frame was cut off, and only then")
    func stopOnBreak() async throws {
        defer { remove() }
        // Its program outlived the service, and may be in the middle of a frame.
        let program = ProcessIdentity(pid: 4242, startedAt: 1)
        let old = try store.add(try request("old"), at: Date())
        try store.change(old.id) {
            ($0.state, $0.startedAt, $0.findings.program) = (.rendering, Date(), program)
        }
        mac.state.withLock { $0.stillRunning = [program] }
        let engine = try engine(held: true)
        try await engine.stop(old.id)
        #expect(try store.job(old.id)?.state == .cancelled && store.job(old.id)?.reason == nil)
        mac.state.withLock { $0.stillRunning = [] }
        await engine.decide()

        let long = try await engine.add(try request("long"))
        let longJob = try await performance("long")
        await longJob.finishFrame()
        await longJob.frameBegins()
        _ = try await engine.add(try request("urgent", frames: "1"), placement: .first)
        await longJob.finishFrame()
        let urgentJob = try await performance("urgent")
        #expect(try await state(long.id, engine) == .pausedForJob)
        try await engine.stop(long.id)
        #expect(try store.job(long.id)?.reason == "Stopped between frames")
        await urgentJob.finishFrame()
        try await waitUntil("both ended") { try store.queue().isEmpty }
    }

    @Test("Pause waits for the frame, closes the program, and resume goes on")
    func pause() async throws {
        defer { remove() }
        let engine = try engine(held: true)
        let job = try await engine.add(try request("shot"))
        let running = try await performance("shot")
        try await engine.pause(job.id)
        #expect(try await state(job.id, engine) == .rendering)
        await running.finishFrame()
        try await waitUntil("it closed") { await running.closed == 1 }
        try await waitUntil("it paused") { try await state(job.id, engine) == .paused }
        await engine.decide()
        #expect(try await state(job.id, engine) == .paused)
        made.withLock { $0 = [:] }
        try await engine.resume(job.id)
        _ = try await performance("shot")
        try await engine.cancel(job.id)
    }

    @Test("Cancelling ends a job in the middle of a frame, and it stays cancelled")
    func cancel() async throws {
        defer { remove() }
        let engine = try engine(held: true)
        let job = try await engine.add(try request("shot"))
        let next = try await engine.add(try request("next"))
        _ = try await performance("shot")
        try await engine.cancel(job.id)
        _ = try await performance("next")
        #expect(try store.job(job.id)?.state == .cancelled)
        #expect(try store.job(job.id)?.reason == nil)
        try await engine.cancel(next.id)
    }

    @Test("A job waits for the ones it depends on, and one on hold waits for a person")
    func waiting() async throws {
        defer { remove() }
        let engine = try engine(held: true)
        let first = try await engine.add(try request("first", frames: "1"))
        let second = try await engine.add(try request("second", frames: "1") { $0.waitsFor = [first.id] })
        let held = try await engine.add(try request("held", frames: "1"), placement: .byHand(.hold))
        #expect(await engine.state(of: second).reason == "Waiting for first")
        #expect(try await state(held.id, engine) == .held)
        await (try await performance("first")).finishFrame()
        await (try await performance("second")).finishFrame()
        try await waitUntil("second finished") { try store.job(second.id)?.state == .finished }
        #expect(made.withLock { $0["held"] } == nil)
        try await engine.resume(held.id)
        await (try await performance("held")).finishFrame()
        try await waitUntil("held finished") { try store.queue().isEmpty }
    }

    @Test(
        "After the service died, it waits for the render that is still running instead of starting a second one"
    )
    func leftOverProgram() async throws {
        defer { remove() }
        let program = ProcessIdentity(pid: 4242, startedAt: 1)
        let job = try store.add(try request("shot"), at: Date())
        try store.change(job.id) {
            $0.state = .rendering
            $0.findings.program = program
        }
        mac.state.withLock { $0.stillRunning = [program] }
        let engine = try engine()
        let other = try await engine.add(try request("other"))
        #expect(try await state(job.id, engine) == .waiting)
        #expect(try await state(other.id, engine) == .waiting, "the GPU is still taken")
        #expect(counter.most == 0)
        func isAtWork(_ id: JobID) async throws -> Bool? {
            try await engine.report(try #require(try store.job(id))) { _ in "" }.isAtWork
        }
        #expect(try await isAtWork(job.id) == true, "cancelling it ends that program")
        #expect(try await isAtWork(other.id) == nil)
        mac.state.withLock { $0.stillRunning = [] }
        await engine.decide()
        try await waitUntil("both finished") { try store.queue().isEmpty }
        #expect(counter.most == 1)
    }

    @Test("A job that is blocked says why, lets others go, and is tried again")
    func blocked() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let isThere = Shared(false)
        struct Drive: Performance {
            let isThere: Bool
            var isLoaded: Bool { false }
            var current: JobRun.Current? { nil }
            func run(
                willRun: @escaping ChildProcess.WillRun, shouldPause: @escaping @Sendable () async -> Bool
            ) async -> JobRun.Outcome {
                isThere ? .finished : .blocked("The drive \"Renders\" isn't connected")
            }
            func close() {}
            func interrupt() {}
        }
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        let engine = try Engine(store: store, mac: mac, clock: clock) { job in
            Drive(isThere: job.request.name == "other" || isThere.withLock { $0 })
        }
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it is blocked") { try await state(job.id, engine) == .paused }
        #expect(await engine.state(of: job).reason == "The drive \"Renders\" isn't connected")
        let other = try await engine.add(try request("other"))
        try await waitUntil("the other finished") { try store.job(other.id)?.state == .finished }
        isThere.withLock { $0 = true }
        await engine.decide()
        #expect(try store.job(job.id)?.state == .waiting)
        time.withLock { $0 += 31 }
        await engine.decide()
        try await waitUntil("it finished") { try store.job(job.id)?.state == .finished }
    }

    private func script(_ name: String) throws -> JobRecord.Request {
        try request(name) {
            $0.isTurn = true
            $0.frames = nil
        }
    }

    @Test("Scripts take turns, one at a time")
    func turns() async throws {
        defer { remove() }
        let engine = try engine()
        let (first, one) = try await engine.turn(try script("first"), caller: nil)
        #expect(await one.itsTurn())
        let (second, other) = try await engine.turn(try script("second"), caller: nil)
        #expect(try store.job(first)?.state == .rendering)
        #expect(try store.job(second)?.state == .waiting)
        await engine.endTurn(first, .finished)
        #expect(await other.itsTurn())
        #expect(try store.job(first)?.state == .finished)
        await engine.endTurn(second, .failed("The script ended with code 3"))
        try await waitUntil("both ended") { try store.queue().isEmpty }
        #expect(try store.job(second)?.reason == "The script ended with code 3")
    }

    @Test("A script can offer a pause between frames, and waits until it gets its place back")
    func checkpoint() async throws {
        defer { remove() }
        let engine = try engine(held: true)
        let (id, turn) = try await engine.turn(try script("script"), caller: nil)
        #expect(await turn.itsTurn())
        // Nobody needs the place, so it goes straight on.
        #expect(try await engine.checkpoint(id) == true)
        #expect(try await state(id, engine) == .rendering)
        _ = try await engine.add(try request("urgent", frames: "1"), placement: .first)
        let pausing = Task { try await engine.checkpoint(id) == true }
        let urgent = try await performance("urgent")
        #expect(try await state(id, engine) == .pausedForJob)
        await urgent.finishFrame()
        #expect(try await pausing.value)
        #expect(try await state(id, engine) == .rendering)
        await engine.endTurn(id, .finished)
        try await waitUntil("all ended") { try store.queue().isEmpty }
        #expect(counter.most == 1)
    }

    @Test("A script whose turn is cancelled while it waits is told not to run")
    func cancelWaitingTurn() async throws {
        defer { remove() }
        mac.state.withLock { $0.hold = .queuePaused }
        let engine = try engine()
        let (id, turn) = try await engine.turn(try script("script"), caller: nil)
        let waiting = Task { await turn.itsTurn() }
        try await engine.cancel(id)
        #expect(await waiting.value == false)
        #expect(try store.job(id)?.state == .cancelled)
        #expect(try store.queue().isEmpty)
    }

    @Test("A cancelled script keeps its place until it has really stopped")
    func cancelRunningTurn() async throws {
        defer { remove() }
        let engine = try engine()
        let (id, turn) = try await engine.turn(try script("script"), caller: nil)
        #expect(await turn.itsTurn())
        _ = try await engine.add(try request("next"))
        try await engine.cancel(id)
        #expect(try await engine.checkpoint(id) == false, "the script has to hear that it was cancelled")
        try await settle()
        #expect(counter.most == 0, "the script may still be using the GPU")
        await engine.endTurn(id, .failed("The script ended with code 1"))
        try await waitUntil("the next one finished") { try store.queue().isEmpty }
        #expect(try store.job(id)?.state == .cancelled)
    }

    @Test("A script that ends while it stands still at a checkpoint is over")
    func endAtCheckpoint() async throws {
        defer { remove() }
        let engine = try engine(held: true)
        let (id, turn) = try await engine.turn(try script("script"), caller: nil)
        #expect(await turn.itsTurn())
        let urgent = try await engine.add(try request("urgent", frames: "1"), placement: .first)
        let pausing = Task { try await engine.checkpoint(id) == true }
        _ = try await performance("urgent")
        await engine.endTurn(id, .failed("The terminal was closed"))
        #expect(try await pausing.value == false)
        try await waitUntil("it is on record") { try store.job(id)?.state == .failed }
        #expect(try store.job(urgent.id)?.state == .rendering)
        try await engine.cancel(urgent.id)
    }
}
