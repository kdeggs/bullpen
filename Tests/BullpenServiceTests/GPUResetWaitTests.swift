import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

@Suite("The wait after a GPU reset", .timeLimit(.minutes(1)))
struct GPUResetWaitTests {
    private let home = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private let store: Store
    private let mac = PretendMac()
    private let counter = Counter()
    private let made = Shared([String: PretendJob]())
    private let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
    private var clock: @Sendable () -> Date { { [time] in time.withLock { $0 } } }

    init() throws { store = try Store(folder: home.appending(path: "service")) }
    private func remove() { try? FileManager.default.removeItem(at: home) }

    private func request(
        _ name: String, _ change: (inout JobRecord.Request) -> Void = { _ in }
    ) -> JobRecord.Request {
        var request = JobRecord.Request(
            name: name, command: ["blender", "-b", "\(name).blend", "-a"], directory: "/", environment: [:],
            sender: Sender(name: "Script"), folder: home.appending(path: name).path,
            frames: FrameSet([1, 2, 3]), workload: .gpu, memoryBytes: 1 << 30, expectedSeconds: 7200,
            waitsFor: [], allowPauses: true)
        change(&request)
        return request
    }
    private func engine(gpuJobs: Int = 1) throws -> Engine {
        var settings = Settings()
        settings.limits.graphicsJobs = gpuJobs
        return try Engine(store: store, mac: mac, settings: settings, clock: clock) { [counter, made] job in
            let one = PretendJob(job.request.name, frames: 5, isHeld: true, counter: counter)
            made.withLock { $0[job.request.name] = one }
            return one
        }
    }
    private func running(_ name: String) async throws -> PretendJob {
        try await waitUntil("\(name) runs") { made.withLock { $0[name] } != nil }
        let job = made.withLock { $0[name]! }
        await job.frameBegins()
        return job
    }
    private func state(_ id: JobID, _ engine: Engine) async throws -> JobReport.State {
        await engine.state(of: try #require(try store.job(id))).state
    }
    private func pass(_ seconds: Double) { time.withLock { $0 += seconds } }
    private func reset() { mac.state.withLock { $0.resets.append(time.withLock { $0 }) } }

    @Test("The Mac stays awake through the wait, and may sleep when nothing is left to do")
    func staysAwake() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await engine.add(request("shot"))
        let shot = try await running("shot")
        reset()
        await engine.decide()
        await shot.finishFrame()
        try await waitUntil("it pauses") { try await state(job.id, engine) == .paused }
        await engine.decide()
        #expect(await engine.isKeptAwake)
        try await engine.cancel(job.id)
        await engine.decide()
        #expect(await !engine.isKeptAwake)
    }

    @Test(
        "When the limit goes down, the job that began last pauses after its frame, however long the frame takes",
        arguments: ["2m", "off"])
    func framesLongerThanTheWait(_ wait: String) async throws {
        defer { remove() }
        let engine = try engine(gpuJobs: 2)
        try await engine.set("reset-wait", to: wait)
        let first = try await engine.add(request("first"))
        let one = try await running("first")
        pass(1)
        let second = try await engine.add(request("second"))
        let two = try await running("second")
        pass(1)
        reset()
        await engine.decide()
        pass(300)
        await engine.decide()
        await two.finishFrame()
        await one.finishFrame()
        try await waitUntil("the second one pauses") { try await state(second.id, engine) != .rendering }
        await one.frameBegins()
        await engine.decide()
        #expect(try await state(first.id, engine) == .rendering)
        #expect(try await state(second.id, engine) == .pausedForJob)
        for id in [first.id, second.id] { try await engine.cancel(id) }
    }

    @Test("A clock that was wrong holds nothing up once it is right, and new resets still count")
    func clockSetBack() async throws {
        defer { remove() }
        let engine = try engine()
        pass(86_400)
        let job = try await engine.add(request("shot"))
        let shot = try await running("shot")
        reset()
        await engine.decide()
        pass(-86_400)
        await engine.decide()
        await shot.finishFrame()
        await shot.frameBegins()
        #expect(await engine.usingTheGPU().hold == nil)
        let later = try self.engine()
        await later.decide()
        #expect(await later.usingTheGPU().hold == nil, "also for the next service")

        pass(60)
        reset()
        await engine.decide()
        #expect(await engine.usingTheGPU().hold == "Waiting after a GPU reset")
        // The day that the first report names comes round.
        pass(86_340)
        await engine.decide()
        #expect(await engine.usingTheGPU().hold == nil)
        try await engine.cancel(job.id)
    }

    @Test(
        "A report that is noticed late still lowers the limit if a job was rendering, and otherwise doesn't")
    func lateReport() async throws {
        defer { remove() }
        reset()
        pass(600)
        let engine = try engine(gpuJobs: 2)
        let job = try await engine.add(request("shot"))
        _ = try await running("shot")
        #expect(await engine.settings.limits.graphicsJobs == 2, "nothing was rendering then")
        pass(10)
        reset()
        pass(130)
        await engine.decide()
        #expect(await engine.settings.limits.graphicsJobs == 1)
        #expect(await engine.usingTheGPU().hold == nil)
        try await engine.cancel(job.id)
    }

    @Test("A longer wait is for the next reset, and a shorter one counts at once")
    func changedWait() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await engine.add(request("shot"))
        _ = try await running("shot")
        reset()
        pass(60)
        await engine.decide()
        try await engine.set("reset-wait", to: "30s")
        #expect(await engine.usingTheGPU().hold == nil)
        try await engine.set("reset-wait", to: "1h")
        pass(120)
        await engine.decide()
        #expect(await engine.usingTheGPU().hold == nil)
        try await engine.cancel(job.id)
    }

    @Test("A frame that resets the GPU each time is set aside, also when it is the trial of a quick job")
    func trialThatResets() async throws {
        defer { remove() }
        let long = PretendJob("long", frames: 500, isHeld: true, counter: counter)
        let worker = PretendWorker()
        for frame in 1...3 { await worker.always(frame, .crash) }
        let engine = try Engine(store: store, mac: mac, clock: clock) { [store] job in
            if job.request.name == "long" { return long }
            var rules = JobRun.Rules()
            rules.pauseBeforeRetry = .milliseconds(20)
            return JobRun(job.id, store: store, worker: worker, rules: rules)
        }
        let host = try await engine.add(request("long") { $0.frames = try? FrameSet(parsing: "1-500") })
        await long.frameBegins()
        let trial = try await engine.add(request("unknown") { $0.expectedSeconds = nil })
        await long.finishFrame()
        var tries = 0
        for _ in 0..<400 where try store.frames(of: trial.id).isEmpty {
            await engine.decide()
            let now = await worker.rendered.count
            // Each crash is a reset. Its report is there before the frame is tried again.
            if now > tries { reset() }
            tries = now
            await engine.decide()
            try await Task.sleep(for: .milliseconds(25))
            pass(61)
            // The long render has to come to its next break.
            if try await state(host.id, engine) == .rendering { await long.finishFrame() }
        }
        #expect(try store.frames(of: trial.id).first?.state == .failed)
        #expect(await worker.rendered.prefix { $0 == 1 }.count == 4)
        for id in [host.id, trial.id] { try await engine.cancel(id) }
    }

    @Test("A trial whose program starts at the second try is still measured in the same break")
    func trialThatStartsLate() async throws {
        defer { remove() }
        let long = PretendJob("long", frames: 50, isHeld: true, counter: counter)
        let worker = PretendWorker()
        await worker.onOpening(.ended(.exited(1)))
        let engine = try Engine(store: store, mac: mac, clock: clock) { [store] job in
            if job.request.name == "long" { return long }
            var rules = JobRun.Rules()
            rules.pauseBeforeRetry = .zero
            return JobRun(job.id, store: store, worker: worker, rules: rules)
        }
        let host = try await engine.add(request("long"))
        await long.frameBegins()
        let trial = try await engine.add(request("unknown") { $0.expectedSeconds = nil })
        await long.finishFrame()
        try await waitUntil("a frame is measured") { try store.frames(of: trial.id).first?.state == .done }
        #expect(try store.events(of: trial.id).count { $0.text.hasPrefix("Rendering one trial frame") } == 1)
        for id in [host.id, trial.id] { try await engine.cancel(id) }
    }

    @Test("A command that waits to be tried again starts over after a restart, without asking anybody")
    func commandAcrossRestart() async throws {
        defer { remove() }
        let log = home.appending(path: "log").path
        let clock = clock
        func make() throws -> Engine {
            try Engine(store: store, mac: mac, clock: clock) { _ in
                CommandRun(
                    .init(
                        command: ["/bin/sh", "-c", "echo try; exit 3"], directory: "/",
                        environment: ["PATH": "/bin:/usr/bin"], log: log),
                    pauseBeforeRetry: .milliseconds(200))
            }
        }
        func tries() -> Int {
            ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        let engine = try make()
        let job = try await engine.add(request("export") { ($0.command, $0.frames) = (["make"], nil) })
        try await waitUntil("it failed once") { tries() == 1 }
        reset()
        await engine.decide()
        try await waitUntil("it waits") { try await state(job.id, engine) == .paused }
        #expect(try store.job(job.id)?.findings.program == nil)
        let next = try make()
        pass(300)
        await next.decide()
        try await waitUntil("it is tried again") { tries() == 2 }
        #expect(try await state(job.id, next) == .rendering)
        try await next.cancel(job.id)
    }
}
