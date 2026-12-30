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
            if job.isWhole {
                return CommandRun(
                    .init(command: ["/bin/sleep", "600"], directory: "/", environment: [:], log: "/dev/null"))
            }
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

    @Test(
        "Jobs that can't pause, or refuse to, keep their places when the limit goes down",
        arguments: [true, false])
    func unableToPause(_ isWhole: Bool) async throws {
        defer { remove() }
        let engine = try engine(gpuJobs: 2)
        let first = try await engine.add(request("first"))
        let one = try await running("first")
        pass(1)
        let other = try await engine.add(
            request("other") {
                if isWhole { ($0.command, $0.frames) = (["make"], nil) } else { $0.allowPauses = false }
            })
        try await waitUntil("both render") { await engine.usingTheGPU().0.count == 2 }
        try await engine.set("gpu-jobs", to: "1")
        await one.finishFrame()
        try await waitUntil("the first one pauses") { try await state(first.id, engine) != .rendering }
        #expect(try await state(other.id, engine) == .rendering)
        for id in [first.id, other.id] { try await engine.cancel(id) }
        try await waitUntil("all is over") { await !engine.isBusy }
    }

    @Test("A script that runs through the wait starts nothing new on the GPU until it is over")
    func stepsWait() async throws {
        defer { remove() }
        let engine = try engine()
        func program(_ pid: Int32) -> ProcessIdentity { .init(pid: pid, startedAt: 1) }
        let (job, turn) = try await engine.turn(
            request("script") { ($0.isTurn, $0.frames) = (true, nil) }, caller: program(1))
        #expect(await turn.itsTurn())
        reset()
        mac.state.withLock { _ = $0.stillRunning.insert(program(10)) }
        await engine.decide()
        let answer = Shared<Engine.StepAnswer?>(nil)
        Task {
            let said = try await engine.step(
                UUID(), of: job, caller: program(10), ancestors: [], workload: .gpu)
            answer.withLock { $0 = said }
        }
        try await settle()
        #expect(answer.withLock { $0 } == nil)
        pass(121)
        await engine.decide()
        try await waitUntil("it may run") { answer.withLock { $0 } != nil }
        await engine.endTurn(job, .finished)
    }

    @Test("The Mac stays awake for a script from before a restart, until the script ends")
    func awakeForLeftOver() async throws {
        defer { remove() }
        let script = ProcessIdentity(pid: 20, startedAt: 1)
        let job = try store.add(request("script") { ($0.isTurn, $0.frames) = (true, nil) }, at: clock())
        try store.change(job.id) {
            $0.state = .rendering
            $0.findings.program = script
        }
        mac.state.withLock { _ = $0.stillRunning.insert(script) }
        let engine = try engine()
        await engine.decide()
        #expect(await engine.isKeptAwake)
        mac.state.withLock { _ = $0.stillRunning.remove(script) }
        await engine.decide()
        // It gets a few seconds to say how it ended.
        pass(6)
        await engine.decide()
        await engine.decide()
        #expect(await !engine.isKeptAwake)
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

    @Test("A preview during the wait says that the job waits, and still where it would stand")
    func preview() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await engine.add(request("shot"))
        _ = try await running("shot")
        try await engine.cancel(job.id)
        // Its program takes a moment to close, and has its place until then.
        try await waitUntil("it has left") { await engine.usingTheGPU().0.isEmpty }
        let next = try await engine.add(request("next"), placement: .byHand(.hold))
        reset()
        await engine.decide()
        let preview = try await engine.preview(request("new"), at: .first)
        #expect(preview.startsNow == false && preview.pauses == nil)
        #expect(preview.line == [nil, next.id])
        #expect(preview.reason?.contains("GPU reset") == true, "\(preview.reason ?? "")")
        #expect(
            try await engine.preview(request("new"), at: .byHand(.hold)).reason
                == engine.state(of: next).reason,
            "what the job itself waits for comes first")
        let added = try await engine.add(request("new"), placement: .first)
        #expect(await engine.state(of: added).reason == preview.reason)
        for id in [next.id, added.id] { try await engine.cancel(id) }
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
        var changed = Settings()
        changed.resetWait = 3600
        let next = try Engine(store: store, mac: mac, settings: changed, clock: clock) { _ in
            PretendJob("shot", frames: 1, isHeld: true, counter: counter)
        }
        await next.decide()
        #expect(await next.usingTheGPU().hold == nil, "also for the next service")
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

    @Test("While the trial frame of a broken job waits to be tried again, the long render goes on")
    func brokenTrial() async throws {
        defer { remove() }
        let long = PretendJob("long", frames: 500, isHeld: true, counter: counter)
        let worker = PretendWorker()
        for frame in 1...3 { await worker.always(frame, .crash) }
        let engine = try Engine(store: store, mac: mac, clock: clock) { [store] job in
            if job.request.name == "long" { return long }
            var rules = JobRun.Rules()
            // Far longer than this test takes.
            rules.pauseBeforeRetry = .seconds(600)
            return JobRun(job.id, store: store, worker: worker, rules: rules)
        }
        let host = try await engine.add(request("long"))
        await long.frameBegins()
        let trial = try await engine.add(request("unknown") { $0.expectedSeconds = nil })
        /// How many tries there were at each pause.
        var pauses: Set<Int> = []
        for _ in 0..<800 where try store.job(trial.id)?.state != .failed {
            let now = await engine.state(of: try #require(try store.job(trial.id)))
            let tries = await worker.rendered.count
            if now == (.paused, "The trial frame failed and will be tried again"), !pauses.contains(tries) {
                pauses.insert(tries)
                for _ in 1...2 {
                    try await waitUntil("the long render goes on") {
                        await engine.isRendering
                    }
                    await long.finishFrame()
                    await engine.decide()
                }
                #expect(await worker.rendered.count == tries, "not right away")
                pass(Engine.beforeNextTrial + 1)
                await engine.decide()
            }
            if try await state(host.id, engine) == .rendering { await long.finishFrame() }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try store.job(trial.id)?.reason == "All 3 frames failed")
        #expect(await worker.rendered.count == 12, "each frame had all of its tries")
        #expect(pauses.count == 9, "one before every further try")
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
