import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

/// What the owner's settings, the drive and earlier jobs do to a job.
@Suite("Sharing the Mac", .timeLimit(.minutes(1)))
struct SharingTests {
    private let home: URL
    private let output: URL
    private let store: Store
    private let mac = PretendMac()
    private let counter = Counter()
    private let made = Shared([String: PretendJob]())

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        output = home.appending(path: "frames")
        store = try Store(folder: home.appending(path: "service"))
    }
    private func remove() { try? FileManager.default.removeItem(at: home) }

    private func request(_ name: String, _ change: (inout JobRecord.Request) -> Void = { _ in })
        -> JobRecord.Request
    {
        var request = JobRecord.Request(
            name: name, command: ["blender", "-b", "\(name).blend", "-a"], directory: "/", environment: [:],
            sender: Sender(name: "Script"), folder: output.path, frames: FrameSet([1, 2, 3]), workload: .gpu,
            memoryBytes: 1 << 30, expectedSeconds: 7200, waitsFor: [], allowPauses: true)
        change(&request)
        return request
    }
    private func engine(_ settings: Settings = Settings(), clock: @escaping @Sendable () -> Date = { Date() })
        throws
        -> Engine
    {
        try Engine(store: store, mac: mac, settings: settings, clock: clock) { [counter, made] job in
            let one = PretendJob(job.request.name, frames: 3, isHeld: true, counter: counter)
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
    private func state(_ id: JobID, _ engine: Engine) async throws -> (JobReport.State, String?) {
        await engine.state(of: try #require(try store.job(id)))
    }

    @Test("A request to go first is over once the job renders anyway")
    func requestIsOver() async throws {
        defer { remove() }
        let engine = try engine()
        mac.state.withLock { $0.hold = .queuePaused }
        let job = try await engine.add(request("shot"))
        let sender = Sender(name: "Codex", project: "/one")
        for placement in [Placement.first, .background] {
            _ = try store.add(
                .init(kind: .move, job: job.id, placement: placement, sender: sender, at: Date()))
        }
        mac.state.withLock { $0.hold = nil }
        await engine.decide()
        _ = try await running("shot")
        #expect(
            try store.openRequests().map(\.placement) == [.background], "that one still changes something")
        try await engine.cancel(job.id)
    }

    @Test("A request to go first stays as long as the job hasn't really begun")
    func requestStays() async throws {
        defer { remove() }
        // Its drive is missing, so it is started and stands in line again.
        let engine = try Engine(store: store, mac: mac) { [store] job in
            JobRun(job.id, store: store, worker: PretendWorker())
        }
        func ask(_ job: JobID) throws {
            _ = try store.add(
                .init(kind: .move, job: job, placement: .first, sender: Sender(name: "Codex"), at: Date()))
        }
        mac.state.withLock { $0.hold = .queuePaused }
        let away = try await engine.add(request("away") { $0.folder = "/Volumes/no such drive/frames" })
        try ask(away.id)
        mac.state.withLock { $0.hold = nil }
        await engine.decide()
        try await waitUntil("it has looked for the drive") {
            try store.job(away.id)?.startedAt != nil && store.job(away.id)?.state == .waiting
        }
        #expect(try store.openRequests().map(\.job) == [away.id])
        try await engine.cancel(away.id)
    }

    @Test("Test frames in front leave a request to go first open, because the rest still has to wait")
    func requestStaysForTests() async throws {
        defer { remove() }
        let engine = try engine()
        mac.state.withLock { $0.hold = .queuePaused }
        let job = try await engine.add(request("shot") { $0.testFrames = FrameSet([1]) })
        _ = try store.add(
            .init(kind: .move, job: job.id, placement: .first, sender: Sender(name: "Codex"), at: Date()))
        mac.state.withLock { $0.hold = nil }
        await engine.decide()
        let shot = try await running("shot")
        #expect(try store.openRequests().count == 1)
        // Approved while one of them renders, it goes on with the rest.
        try await engine.approve(job.id)
        await shot.finishFrame()
        await shot.frameBegins()
        #expect(try store.openRequests().isEmpty)
        // One that comes now is about its place among the others, which can still change.
        _ = try store.add(
            .init(kind: .move, job: job.id, placement: .first, sender: Sender(name: "Codex"), at: Date()))
        await shot.finishFrame()
        await shot.frameBegins()
        #expect(try store.openRequests().count == 1)
        try await engine.cancel(job.id)
    }

    @Test("Stop ends a job after its frame, and resume takes it up again")
    func stop() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await engine.add(request("shot"))
        let shot = try await running("shot")
        try await engine.stop(job.id)
        #expect(try await state(job.id, engine) == (.rendering, "Stopping after this frame"))
        await shot.finishFrame()
        try await waitUntil("it stopped") { try store.job(job.id)?.state == .cancelled }
        #expect(try store.job(job.id)?.endedAt != nil)
        #expect(
            try store.job(job.id)?.reason == "Stopped between frames", "unlike a cancel in the middle of one")
        try await waitUntil("it says so") {
            try store.events(of: job.id).last?.text == "Stopped after the current frame"
        }
        made.withLock { $0 = [:] }
        try await engine.resume(job.id)
        _ = try await running("shot")
        // The service may go away before the frame ends. The wish stays.
        try store.change(job.id) { $0.state = .stopping }
        #expect(try store.job(job.id)?.afterRestart.state == .cancelled)
        try await engine.cancel(job.id)
        try await waitUntil("it is gone") { await !engine.isBusy }
        let cut = try store.add(request("cut"), at: Date())
        try store.change(cut.id) { $0.state = .stopping }
        _ = try self.engine()
        #expect(try store.job(cut.id)?.state == .cancelled && store.job(cut.id)?.endedAt != nil)
        // Without a program there is no frame to wait for.
        mac.state.withLock { $0.hold = .queuePaused }
        let waiting = try await engine.add(request("waiting"))
        try await engine.stop(waiting.id)
        #expect(try store.job(waiting.id)?.state == .cancelled && store.job(waiting.id)?.reason == nil)
    }

    @Test("A low battery pauses a render between two frames, and it goes on with power")
    func battery() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await engine.add(request("shot"))
        let shot = try await running("shot")
        mac.state.withLock { $0.power = PowerState(isOnBattery: true, percent: 15) }
        await engine.decide()
        await shot.finishFrame()
        try await waitUntil("it pauses") { try await state(job.id, engine).0 == .paused }
        await engine.decide()
        #expect(try await state(job.id, engine) == (.paused, "Waiting for power. The battery is at 15%"))
        mac.state.withLock { $0.power = PowerState(isOnBattery: false, percent: 15) }
        await engine.decide()
        await shot.frameBegins()
        #expect(try await state(job.id, engine).0 == .rendering)
        try await engine.cancel(job.id)
    }

    @Test("After a GPU reset everything waits, then one GPU job runs at a time")
    func gpuReset() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        var settings = Settings()
        settings.limits.graphicsJobs = 2
        let engine = try engine(settings, clock: clock)
        let first = try await engine.add(request("first"))
        let render = try await running("first")
        let reset = clock().addingTimeInterval(40)
        time.withLock { $0 += 42 }
        mac.state.withLock { $0.resets = [reset] }
        let second = try await engine.add(request("second"))
        #expect(try await state(second.id, engine) == (.waiting, "Waiting after a GPU reset"))
        await render.finishFrame()
        try await waitUntil("it pauses") { try await state(first.id, engine).0 == .paused }

        time.withLock { $0 = reset + 119 }
        await engine.decide()
        #expect(try await state(first.id, engine) == (.paused, "Waiting after a GPU reset"))
        time.withLock { $0 = reset + 121 }
        await engine.decide()
        await render.frameBegins()
        #expect(try await state(second.id, engine) == (.waiting, "Queued behind first"))
        #expect(try store.setting("gpu-jobs") == "1", "it stays that way until the owner changes it")
        #expect(
            try store.events(of: first.id).contains {
                $0.kind == .gpuReset
                    && $0.text == "The GPU was reset. From now on, one GPU job runs at a time"
            })
        #expect(await engine.gpuResetAt == reset)

        // The report is still there, and says nothing new.
        try await engine.set("gpu-jobs", to: "2")
        _ = try await running("second")
        #expect(await engine.settings.limits.graphicsJobs == 2)
        for id in [first.id, second.id] { try await engine.cancel(id) }
    }

    @Test("A wait after a GPU reset goes on after the service restarts, and old reports start none")
    func gpuResetBefore() async throws {
        defer { remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        mac.state.withLock { $0.resets = [now - 86_400, now + 86_400] }
        let job = try store.add(request("shot"), at: now)
        let engine = try engine(clock: { now })
        await engine.decide()
        _ = try await running("shot")
        #expect(await engine.gpuResetAt == nil)
        try await engine.cancel(job.id)

        try store.record(gpuReset: now - 30)
        mac.state.withLock { $0.resets = [] }
        let later = try self.engine(clock: { now })
        let waiting = try await later.add(request("later"))
        #expect(try await state(waiting.id, later) == (.waiting, "Waiting after a GPU reset"))
    }

    @Test("Frames that were rendering during a GPU reset are listed")
    func framesDuringReset() async throws {
        defer { remove() }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let job = try store.add(request("shot"), at: start)
        for frame in 1...3 {
            try store.record(
                FrameRecord(
                    job: job.id, frame: frame, state: .done, files: [], seconds: 60, attempts: 1,
                    at: start + Double(frame) * 60))
        }
        try store.record(gpuReset: start + 90)
        let report = try await engine().report(try #require(try store.job(job.id)), isDetailed: true) { _ in
            ""
        }
        #expect(report.details?.framesDuringReset == FrameSet([2]))
        try store.change(job.id) { $0.request.workload = .cpu }
        let onCPU = try await engine().report(try #require(try store.job(job.id)), isDetailed: true) { _ in ""
        }
        #expect(onCPU.details?.framesDuringReset == nil)
    }

    @Test("The queue says when each job should be done, unless somebody has to do something first")
    func finishTimes() async throws {
        defer { remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = try engine(clock: { now })
        let first = try await engine.add(request("first"))
        _ = try await running("first")
        let second = try await engine.add(request("second") { $0.expectedSeconds = 600 })
        let held = try await engine.add(request("held"), placement: .byHand(.hold))
        let plan = try await engine.finishPlan()
        #expect(plan.finish[first.id] == (now + 7200)...(now + 7200))
        #expect(plan.finish[second.id] == (now + 7800)...(now + 7800))
        #expect(plan.finish[held.id] == nil)
        let report = try await engine.report(second, plan: plan) { _ in "" }
        #expect(report.timeLeft?.latestFinish == now + 7800)

        mac.state.withLock { $0.hold = .battery(percent: 5) }
        await engine.decide()
        #expect(try await engine.finishPlan().finish.isEmpty, "nobody knows when there is power again")
        mac.state.withLock { ($0.hold, $0.resets) = (nil, [now]) }
        await engine.decide()
        #expect(try await engine.finishPlan().finish[second.id] == (now + 7920)...(now + 7920))
        for id in [first.id, second.id, held.id] { try await engine.cancel(id) }
    }

    @Test("Nobody gets a finish time that depends on something nobody can know")
    func unknownFinish() async throws {
        defer { remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = try engine(clock: { now })
        func finish(_ id: JobID) async throws -> ClosedRange<Date>? {
            try await engine.finishPlan().finish[id]
        }

        mac.state.withLock { $0.outside = ["Blender"] }
        let first = try await engine.add(request("first"))
        #expect(try await finish(first.id) == nil, "somebody else's render has no end that Bullpen knows")
        mac.state.withLock { ($0.outside, $0.freeDisk) = ([], 1) }
        await engine.decide()
        #expect(try await finish(first.id) == nil, "the disk is full")
        mac.state.withLock { $0.freeDisk = nil }
        await engine.decide()
        let render = try await running("first")
        let second = try await engine.add(request("second") { $0.expectedSeconds = 600 })
        #expect(try await finish(second.id) == (now + 7800)...(now + 7800))

        try store.record(
            FrameRecord(job: first.id, frame: 1, state: .done, files: [], seconds: 60, attempts: 1, at: now))
        try await engine.stop(first.id)
        #expect(try await finish(first.id) == nil, "it won't be done")
        #expect(
            try await finish(second.id) == (now + 660)...(now + 660),
            "and gives its place away after its frame")
        await render.finishFrame()
        _ = try await running("second")

        let tested = try await engine.add(request("tested") { $0.testFrames = FrameSet([1]) })
        #expect(try await finish(tested.id) == nil, "somebody has to look at its test frames")
        try await engine.approve(tested.id)
        #expect(try await finish(tested.id) == (now + 7800)...(now + 7800))
        for id in [second.id, tested.id] { try await engine.cancel(id) }
    }

    @Test("The plan knows about GPU steps of a script, and about frames before the first one is done")
    func planSeesSteps() async throws {
        defer { remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = try engine(clock: { now })
        func program(_ pid: Int32) -> ProcessIdentity { .init(pid: pid, startedAt: 1) }
        let (script, turn) = try await engine.turn(
            request("script") {
                ($0.isTurn, $0.frames, $0.folder, $0.workload) = (true, nil, nil, .cpu)
            }, caller: program(1))
        #expect(await turn.itsTurn())
        mac.state.withLock { _ = $0.stillRunning.insert(program(10)) }
        _ = try await engine.step(UUID(), of: script, caller: program(10), ancestors: [], workload: .gpu)
        let next = try await engine.add(request("next") { $0.expectedSeconds = 1000 })
        #expect(await engine.state(of: next).reason == "Queued behind script")
        #expect(try await engine.finishPlan().finish[next.id]?.upperBound == now + 8200)
        mac.state.withLock { _ = $0.stillRunning.remove(program(10)) }
        await engine.stepEnded(program(10))
        await engine.endTurn(script, .finished)
        _ = try await running("next")

        // Nobody has seen a frame of it yet. A third of its time is one of its three frames.
        let quick = try await engine.add(
            request("quick") { ($0.expectedSeconds, $0.frames) = (60, FrameSet([1])) })
        let finish = try await engine.finishPlan().finish[quick.id]?.upperBound.timeIntervalSince(now) ?? 0
        #expect(390..<400 ~= finish, "\(finish)")
        for id in [next.id, quick.id] { try await engine.cancel(id) }
    }

    @Test("Finish times follow the set hours, one job at a time, and a script from before a restart")
    func plannedLikeItRuns() async throws {
        defer { remove() }
        let noon = try #require(
            Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 12)))
        let script = ProcessIdentity(pid: 20, startedAt: 1)
        let old = try store.add(
            request("script") { ($0.isTurn, $0.frames, $0.workload) = (true, nil, .cpu) }, at: noon - 7000)
        try store.change(old.id) {
            ($0.state, $0.startedAt, $0.findings.program) = (.rendering, noon - 7000, script)
        }
        mac.state.withLock { _ = $0.stillRunning.insert(script) }
        var settings = Settings()
        settings.hours = .init(start: 22 * 60, end: 7 * 60)
        let engine = try engine(settings, clock: { noon })
        await engine.decide()
        func finish(_ id: JobID) async throws -> Date? {
            try await engine.finishPlan().finish[id]?.upperBound
        }
        #expect(try await finish(old.id) == noon + 200, "it has run for 7000 of its 7200 seconds")
        let long = try await engine.add(request("long"))
        #expect(try await finish(long.id) == noon + 12 * 3600)

        mac.state.withLock { $0.idle = 10 }
        let short = try await engine.add(request("short") { ($0.expectedSeconds, $0.workload) = (600, .cpu) })
        #expect(await engine.state(of: short).reason == "Queued behind script")
        #expect(
            try await finish(short.id) == noon + 800, "somebody uses the Mac, so it comes after the script")
        for id in [old.id, long.id, short.id] { try await engine.cancel(id) }
    }

    @Test("A frame in progress and loading the scene are part of the time left")
    func currentAndLoading() async throws {
        defer { remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        mac.state.withLock { $0.hold = .queuePaused }
        let engine = try engine(clock: { now })
        let job = try await engine.add(request("shot") { $0.frames = try? FrameSet(parsing: "1-40") })
        for frame in 1...30 {
            try store.record(
                FrameRecord(
                    job: job.id, frame: frame, state: .done, files: [], seconds: 60, attempts: 1,
                    at: now + Double(frame)))
        }
        func most() async throws -> Double {
            let now = try #require(try store.job(job.id))
            let left = try await engine.report(now) { _ in "" }.timeLeft
            return try #require(left).mostSeconds
        }
        let without = try await most()
        try store.change(job.id) { $0.findings.loadingSeconds = 500 }
        #expect(try await most() == without + 500)
        try store.forget([30], of: job.id)
        #expect(try await most() > without + 540, "it notices that a frame is gone")
    }

    @Test("The scheduler and the time left use the same forecast, and the frame in progress counts")
    func oneForecast() async throws {
        defer { remove() }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let engine = try engine(clock: { now })
        let job = try await engine.add(request("shot") { $0.frames = try? FrameSet(parsing: "1-21") })
        let shot = try await running("shot")
        // The heavy part is at the end, and the last frames say nothing about it.
        for (index, frame) in [1, 21, 11, 2, 3, 4, 5, 6].enumerated() {
            let seconds = frame == 21 ? 600.0 : frame == 11 ? 300 : 60
            try store.record(
                FrameRecord(
                    job: job.id, frame: frame, state: .done, files: [], seconds: seconds, attempts: 1,
                    at: now + Double(index)))
        }
        let known = try #require(try store.job(job.id))
        func left() async throws -> TimeLeft {
            try #require(try await engine.report(known) { _ in "" }.timeLeft)
        }
        let before = try await left()
        guard case .seconds(let seconds) = await engine.forecast(known, isOpen: true) else {
            return #expect(Bool(false))
        }
        #expect(before.leastSeconds < seconds && seconds < before.mostSeconds)
        #expect(seconds > 3000, "13 frames as heavy as the last few would take 780 seconds")

        // Half of frame 7 took 500 seconds, although it lies between light ones.
        shot.frame.withLock { $0 = .init(frame: 7, began: now - 500, samplesDone: 64, samples: 128) }
        #expect(try await left().mostSeconds > before.mostSeconds + 300)
        try await engine.cancel(job.id)
    }

    @Test("It says why frames take longer only if something began when they did")
    func slowdown() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let engine = try engine(clock: { time.withLock { $0 } })
        let job = try await engine.add(request("shot") { $0.frames = try? FrameSet(parsing: "1-100") })
        _ = try await running("shot")
        var frame = 0
        func render(_ seconds: Double, _ count: Int) throws {
            for _ in 0..<count {
                frame += 1
                time.withLock { $0 += seconds }
                try store.record(
                    FrameRecord(
                        job: job.id, frame: frame, state: .done, files: [], seconds: seconds, attempts: 1,
                        at: time.withLock { $0 }))
            }
        }
        func reason() async throws -> String? {
            await engine.decide()
            return try await engine.report(try #require(try store.job(job.id))) { _ in "" }.timeLeft?.slowdown
        }
        let early = try await engine.add(request("early") { $0.workload = .cpu })
        _ = try await running("early")
        try render(10, 14)
        try render(20, 3)
        #expect(try await reason() == nil, "the job beside it was there before")
        let export = try await engine.add(request("export") { $0.workload = .cpu })
        _ = try await running("export")
        #expect(try await reason() == nil, "it began after the slow frames")
        try render(40, 3)
        #expect(try await reason() == "Frames take longer while export runs beside it")
        for id in [early.id, export.id] { try await engine.cancel(id) }
        try render(10, 14)
        #expect(try await reason() == nil)
        mac.state.withLock { $0.outside = ["Blender"] }
        await engine.decide()
        // Another decision may have been under way, and this one comes right after it.
        try await settle()
        try render(20, 3)
        #expect(
            try await reason() == "Frames take longer while Blender, started outside Bullpen, uses the GPU")
        mac.state.withLock { $0.outside = [] }
        try render(10, 14)
        mac.state.withLock { $0.isHot = true }
        await engine.decide()
        try await settle()
        try render(20, 3)
        #expect(try await reason() == "Frames take longer while the Mac is hot")
        try await engine.cancel(job.id)
    }

    @Test("A hot Mac and little memory are written down once each time, with the jobs that rendered then")
    func trouble() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let engine = try engine(clock: { time.withLock { $0 } })
        func set(hot: Bool, short: Bool, after seconds: Double) async throws {
            mac.state.withLock { ($0.isHot, $0.isShortOfMemory) = (hot, short) }
            time.withLock { $0 += seconds }
            await engine.decide()
            try await settle()
        }
        // While nothing renders, it is no issue of Bullpen.
        try await set(hot: true, short: true, after: 1)
        let shot = try await engine.add(request("shot"))
        let export = try await engine.add(request("export") { $0.workload = .cpu })
        _ = try await running("shot")
        _ = try await running("export")
        let waiting = try await engine.add(request("waiting"))
        func issues(_ kind: JobEvent.Kind) throws -> [JobID] {
            try store.issues(since: .distantPast, limit: 50).filter { $0.event.kind == kind }.map(\.job)
                .sorted()
        }
        try await set(hot: false, short: false, after: 3600)
        let before = try issues(.hot).count
        for _ in 0..<5 { try await set(hot: true, short: false, after: 60) }
        #expect(try issues(.hot).count == before + 2)
        // It cools down for a moment, and that is still the same time.
        try await set(hot: false, short: false, after: 60)
        try await set(hot: true, short: false, after: 60)
        #expect(try issues(.hot).count == before + 2)
        let memory = try issues(.lowMemory).count
        try await set(hot: false, short: true, after: 1200)
        #expect(try issues(.lowMemory).count == memory + 2 && issues(.hot).count == before + 2)
        try await set(hot: true, short: false, after: 1200)
        #expect(try issues(.hot).count == before + 4)
        // One that starts while it is still hot is hit too, and once.
        let late = try await engine.add(request("late") { $0.workload = .cpu })
        _ = try await running("late")
        for _ in 0..<3 { try await set(hot: true, short: false, after: 60) }
        #expect(try issues(.hot).filter { $0 == late.id }.count == 1 && issues(.hot).count == before + 5)
        // An hour of it is still one time, also for the next service.
        for _ in 0..<12 { try await set(hot: true, short: false, after: 300) }
        #expect(try issues(.hot).count == before + 5)
        #expect(try #require(store.job(late.id)?.findings.hotAt) > time.withLock { $0 } - 600)
        try await engine.cancel(late.id)
        #expect(try !issues(.hot).contains(waiting.id) && !issues(.lowMemory).contains(waiting.id))
        for id in [shot.id, export.id, waiting.id] { try await engine.cancel(id) }
    }

    @Test(
        "Once the early frames are over, the rest moves to the background, wherever the job stood until then")
    func rest() async throws {
        defer { remove() }
        let engine = try engine()
        func add(_ name: String) async throws -> JobRecord {
            try await engine.add(
                request(name) {
                    ($0.frames, $0.firstFrames) = (FrameSet(1...20), FrameSet([7]))
                    ($0.everyNth, $0.restInBackground) = (10, true)
                })
        }
        func finish(_ frames: [Int], of job: JobRecord, as state: FrameRecord.State = .done) async throws {
            for frame in frames {
                try store.record(
                    FrameRecord(
                        job: job.id, frame: frame, state: state, files: [], seconds: 5, attempts: 1,
                        at: Date()))
            }
            await engine.decide()
            try await settle()
        }
        func place(_ job: JobRecord) throws -> Placement? { try store.job(job.id)?.placement }
        let shot = try await add("shot")
        let (other, held) = (try await add("other"), try await add("held"))
        try await engine.place(held.id, .byHand(.hold))
        try await engine.place(other.id, .byHand(.next))
        try await finish([7, 1], of: shot)
        try await finish([11], of: shot, as: .placing)
        #expect(try place(shot) == .automatic, "frame 11 isn't in its place yet")
        try await finish([11], of: shot)
        try await finish([7, 1, 11], of: other)
        try await finish([7, 1, 11], of: held)
        #expect(try place(shot) == .background && place(other) == .background)
        #expect(try place(held) == .byHand(.hold), "it would start by itself")
        try await engine.resume(held.id)
        await engine.decide()
        #expect(try place(held) == .background)
        let words = try store.events(of: shot.id).map(\.text)
        #expect(words.contains("The rest runs in the background from here on"))
        // Somebody who places a held one with only the rest left means the rest.
        let last = try await add("last")
        try await engine.place(last.id, .byHand(.hold))
        try await finish([7, 1, 11], of: last)
        try await engine.place(last.id, .byHand(.next))
        await engine.decide()
        #expect(try place(last) == .byHand(.next))
        try await engine.cancel(last.id)
        // From then on, whoever moves it decides.
        try await engine.place(shot.id, .automatic)
        await engine.decide()
        #expect(try place(shot) == .automatic)
        for job in [shot, other, held] { try await engine.cancel(job.id) }
    }

    @Test(
        "The energy of a render counts only while it has the GPU for itself, and shows only if most of it was measured"
    )
    func energy() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let engine = try engine(clock: { time.withLock { $0 } })
        let shot = try await engine.add(request("shot") { $0.frames = FrameSet(1...100) })
        let render = try await running("shot")
        func pass(_ seconds: Double, watts: Double?, times: Int = 1) async {
            for _ in 0..<times {
                time.withLock { $0 += seconds }
                await engine.note(gpuWatts: watts, at: time.withLock { $0 })
            }
        }
        func joules() throws -> Double? { try store.job(shot.id)?.findings.energyJoules }
        func shown() async throws -> Double? {
            let job = try #require(try store.job(shot.id))
            return try await engine.report(job, isDetailed: true) { _ in "" }.details?.gpuWattHours
        }
        // The scene loads, and no frame has begun.
        await pass(10, watts: 60, times: 30)
        #expect(try joules() == nil)
        render.frame.withLock { $0 = .init(frame: 1, began: time.withLock { $0 }) }
        await pass(10, watts: 60, times: 36)
        #expect(try joules() == 360 * 60)
        #expect(try await shown() == 6)
        // Another render on the GPU, no reading, or a long gap: nobody knows whose or how much.
        mac.state.withLock { $0.outside = ["Blender"] }
        await engine.decide()
        try await settle()
        await pass(10, watts: 60, times: 2)
        mac.state.withLock { $0.outside = [] }
        await engine.decide()
        try await settle()
        await pass(10, watts: nil, times: 2)
        await pass(3000, watts: 60)
        #expect(try joules() == 360 * 60)
        #expect(try await shown() == nil, "too much of it is unknown")
        try await engine.cancel(shot.id)
    }

    @Test("The finish times of others count on the rest moving out of the way")
    func restInThePlan() async throws {
        defer { remove() }
        let engine = try engine()
        let shot = try await engine.add(
            request("shot") {
                ($0.frames, $0.firstFrames, $0.restInBackground) = (
                    FrameSet(1...100), FrameSet([1, 2]), true
                )
                $0.expectedSeconds = 100 * 600
            })
        _ = try await running("shot")
        let other = try await engine.add(request("other") { $0.expectedSeconds = 7200 })
        let plan = try await engine.finishPlan().finish
        let (first, second) = (try #require(plan[other.id]), try #require(plan[shot.id]))
        // Two frames of 10 minutes and the 2 hours, and not the 16 hours of the whole shot.
        #expect(first.upperBound.timeIntervalSinceNow < 4 * 3600)
        #expect(second.upperBound > first.upperBound)
        // On hold it doesn't move, and the plan doesn't promise that.
        try await engine.place(shot.id, .byHand(.hold))
        let held = try #require(try await engine.finishPlan().finish[other.id])
        // Also before the owner allows it.
        try await engine.place(shot.id, .automatic)
        let effect = try await engine.effect(of: .byHand(.hold), on: shot.id)
        #expect(effect.changes.map(\.job).contains(other.id))
        // With only the rest left, a place on top of the queue is for the rest, and others wait for all of it.
        for frame in 1...2 {
            try store.record(
                FrameRecord(
                    job: shot.id, frame: frame, state: .done, files: [], seconds: 600, attempts: 1, at: Date()
                ))
        }
        try await engine.place(shot.id, .byHand(.hold))
        let all = try await engine.effect(of: .byHand(.next), on: shot.id).changes
        try await engine.place(shot.id, .byHand(.next))
        let real = try await engine.finishPlan().finish
        #expect(real[other.id] != nil)
        for change in all {
            let time = try #require(change.finishThen?.latest)
            let later = try #require(real[change.job]).upperBound
            #expect(abs(time.timeIntervalSince(later)) < 120, "\(change)")
        }
        for id in [shot.id, other.id] { try await engine.cancel(id) }
    }

    @Test("While somebody uses the Mac, one job runs at a time, whatever it uses")
    func oneAtATime() async throws {
        defer { remove() }
        mac.state.withLock { $0.idle = 10 }
        let engine = try engine()
        let render = try await engine.add(request("render"))
        _ = try await running("render")
        let export = try await engine.add(request("export") { $0.workload = .cpu })
        try await settle()
        #expect(try await state(export.id, engine) == (.waiting, "Queued behind render"))
        mac.state.withLock { $0.idle = 1000 }
        await engine.decide()
        _ = try await running("export")
        #expect(counter.most == 2)
        for id in [render.id, export.id] { try await engine.cancel(id) }
    }

    @Test("When somebody sits down, the job that began first goes on, and the others pause after their frame")
    func sitsDown() async throws {
        defer { remove() }
        let engine = try engine()
        let render = try await engine.add(request("render"))
        _ = try await running("render")
        let other = try await engine.add(request("other") { $0.workload = .cpu })
        let job = try await running("other")
        mac.state.withLock { $0.idle = 10 }
        await engine.decide()
        await job.finishFrame()
        try await waitUntil("it pauses") { try await state(other.id, engine).0 != .rendering }
        await engine.decide()
        #expect(try await state(render.id, engine).0 == .rendering)
        #expect(try await state(other.id, engine).1 == "Paused for render")
        for id in [render.id, other.id] { try await engine.cancel(id) }
    }

    @Test("A wait for power doesn't use up the time for quick jobs")
    func holdsAreNotQuickJobs() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let engine = try engine(clock: { time.withLock { $0 } })
        let long = try await engine.add(request("long"))
        let render = try await running("long")
        mac.state.withLock { $0.hold = .battery(percent: 5) }
        await engine.decide()
        await render.finishFrame()
        try await waitUntil("it pauses") { try await state(long.id, engine).0 == .paused }
        time.withLock { $0 += 20 * 60 }
        mac.state.withLock { $0.hold = nil }
        await engine.decide()
        await render.frameBegins()
        let quick = try await engine.add(request("quick") { $0.expectedSeconds = 30 })
        #expect(try await state(quick.id, engine).1 == "Runs after the current frame of long")
        for id in [long.id, quick.id] { try await engine.cancel(id) }
    }

    @Test("Long renders keep to their hours, and short ones don't have to")
    func hours() async throws {
        defer { remove() }
        var settings = Settings()
        settings.hours = .init(start: 22 * 60, end: 7 * 60)
        let evening = Calendar.current.date(
            from: DateComponents(year: 2027, month: 1, day: 4, hour: 21, minute: 0))!
        let time = Shared(evening)
        let engine = try engine(settings, clock: { time.withLock { $0 } })
        let long = try await engine.add(request("long"))
        #expect(try await state(long.id, engine) == (.waiting, "Waiting for the hours set for long renders"))
        let unknown = try await engine.add(request("unknown") { $0.expectedSeconds = nil })
        #expect(
            try await state(unknown.id, engine).1 == "Waiting for the hours set for long renders",
            "it may take all night")
        try await engine.cancel(unknown.id)
        let short = try await engine.add(request("short") { $0.expectedSeconds = 600 })
        _ = try await running("short")
        try await engine.cancel(short.id)
        time.withLock { $0 += 2 * 3600 }
        await engine.decide()
        let job = try await running("long")
        time.withLock { $0 += 9 * 3600 }
        await job.finishFrame()
        try await waitUntil("it pauses in the morning") { try await state(long.id, engine).0 == .paused }
        try await engine.cancel(long.id)
    }

    @Test("The last job with the same command says what this one needs")
    func past() async throws {
        defer { remove() }
        let old = try store.add(request("shot"), at: Date())
        try store.change(old.id) {
            $0.state = .finished
            $0.startedAt = Date()
            $0.findings.memoryBytes = 20 << 30
        }
        for frame in 1...3 {
            try store.record(
                FrameRecord(
                    job: old.id, frame: frame, state: .done, files: [], seconds: 60, attempts: 1, at: Date()))
        }
        mac.state.withLock { $0.hold = .queuePaused }
        let engine = try engine()
        let again = try await engine.add(request("shot") { $0.expectedSeconds = nil })
        #expect(again.findings.memoryBytes == 20 << 30)
        let report = try await engine.report(again) { _ in "" }
        #expect(report.timeLeft == TimeLeft(leastSeconds: 153, mostSeconds: 207, basedOn: .pastRender))
        // A run that was cut off may not have reached its peak.
        try store.change(old.id) {
            $0.state = .cancelled
            $0.request.command = ["./export.sh"]
        }
        try store.forget([1, 2, 3], of: old.id)
        let export = try await engine.add(request("export") { $0.command = ["./export.sh"] })
        #expect(export.findings.memoryBytes == nil)
        let other = try await engine.add(request("other") { $0.expectedSeconds = nil })
        #expect(try await engine.report(other) { _ in "" }.timeLeft == nil, "nothing to go by")
    }

    @Test("Time left waits for three frames, and is a range around what is left")
    func timeLeft() async throws {
        defer { remove() }
        mac.state.withLock { $0.hold = .queuePaused }
        let engine = try engine()
        let job = try await engine.add(
            request("shot") {
                $0.frames = try? FrameSet(parsing: "1-103")
                $0.expectedSeconds = nil
            })
        for (frame, seconds) in [(1, 70.0), (2, 72), (3, 74)] {
            #expect(try await engine.report(job) { _ in "" }.timeLeft == nil)
            try store.record(
                FrameRecord(
                    job: job.id, frame: frame, state: .done, files: [], seconds: seconds, attempts: 1,
                    at: Date()))
        }
        let left = try #require(try await engine.report(job) { _ in "" }.timeLeft)
        #expect(left.basedOn == .recentFrames)
        #expect(left.leastSeconds < 7200 && left.leastSeconds > 3600)
        #expect(left.mostSeconds > 7200 && left.mostSeconds < 14400)
        for frame in 4...53 {
            try store.record(
                FrameRecord(
                    job: job.id, frame: frame, state: .done, files: [], seconds: 72, attempts: 1, at: Date()))
        }
        let later = try #require(try await engine.report(job) { _ in "" }.timeLeft)
        #expect(later.leastSeconds < 3600 && later.leastSeconds > 3200, "it narrows as frames finish")
        #expect(later.mostSeconds > 3600 && later.mostSeconds < 4100)
    }

    @Test("The time left of a whole job counts down, and ends when nobody knows any more")
    func countsDown() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let engine = try engine(clock: { time.withLock { $0 } })
        let job = try await engine.add(
            request("export") {
                $0.command = ["./export.sh"]
                $0.frames = nil
                $0.expectedSeconds = 3600
            })
        _ = try await running("export")
        func left() async throws -> TimeLeft? {
            try await engine.report(try #require(try store.job(job.id))) { _ in "" }.timeLeft
        }
        #expect(try await left() == TimeLeft(leastSeconds: 3600, mostSeconds: 3600, basedOn: .submitter))
        time.withLock { $0 += 3000 }
        #expect(try await left() == TimeLeft(leastSeconds: 600, mostSeconds: 600, basedOn: .submitter))
        time.withLock { $0 += 3000 }
        #expect(try await left() == nil)
        try await engine.cancel(job.id)
    }

    @Test("While a job stands still, its time left does too")
    func standsStill() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let engine = try engine(clock: { time.withLock { $0 } })
        let job = try await engine.add(request("shot"))
        let shot = try await running("shot")
        time.withLock { $0 += 600 }
        mac.state.withLock { $0.hold = .queuePaused }
        await engine.decide()
        await shot.finishFrame()
        try await waitUntil("it stands still") { try await state(job.id, engine).0 == .paused }
        time.withLock { $0 += 3 * 3600 }
        let left = try await engine.report(try #require(try store.job(job.id))) { _ in "" }.timeLeft
        #expect(left == TimeLeft(leastSeconds: 6600, mostSeconds: 6600, basedOn: .submitter))
        try await engine.cancel(job.id)
    }

    // MARK: Storage

    private func run(_ job: JobID, _ worker: PretendWorker) async -> JobRun.Outcome {
        var rules = JobRun.Rules()
        rules.pauseBeforeRetry = .zero
        return await JobRun(job, store: store, worker: worker, rules: rules).run { false }
    }

    @Test("Frames that are there already are replaced only when asked, and the old ones are kept")
    func replacing() async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: output.appending(path: "2.png"))
        let job = try store.add(request("shot"), at: Date())
        guard case .inTheWay(let reason) = await run(job.id, PretendWorker()) else {
            return #expect(Bool(false))
        }
        #expect(reason.hasSuffix("bullpen resume \(job.id) --replace"))
        try store.change(job.id) { $0.request.replaces = true }
        let worker = PretendWorker()
        #expect(await run(job.id, worker) == .finished)
        #expect(await worker.rendered == [3], "frame 2 was rendered before")
        #expect(try Data(contentsOf: output.appending(path: "2.png")) == tinyPNG)
        let kept = FileManager.default.enumerator(
            at: output.appending(path: ".bullpen/replaced"), includingPropertiesForKeys: nil)
        let files = (kept?.allObjects as? [URL])?.filter { $0.lastPathComponent == "2.png" } ?? []
        #expect(try files.map { try Data(contentsOf: $0) } == [Data("old".utf8)])
    }

    @Test("Another drive with the same name isn't used")
    func otherDrive() async throws {
        defer { remove() }
        let job = try store.add(request("shot"), at: Date())
        #expect(await run(job.id, PretendWorker()) == .finished)
        let volume = try #require(try store.job(job.id)?.findings.volume)
        try store.forget([1], of: job.id)
        try store.change(job.id) {
            $0.findings.volume?.id = "another"
            $0.findings.volume?.name = "Renders"
        }
        #expect(
            await run(job.id, PretendWorker())
                == .blocked("frames is on another drive than before. Connect Renders"))
        #expect(!volume.id.isEmpty)
        // A scene that saves on another drive now isn't held to the old one.
        let moved = home.appending(path: "moved").path
        try store.change(job.id) { $0.request.folder = nil }
        let worker = PretendWorker(folder: moved)
        #expect(
            await run(job.id, worker) == .blocked("frames is on another drive than before. Connect Renders"))
        try store.change(job.id) {
            $0.findings.volume?.id = volume.id
            $0.state = .waiting
        }
        #expect(await run(job.id, worker) == .finished)
        #expect(try store.job(job.id)?.findings.folder == moved)
        #expect(
            try store.job(job.id)?.findings.warnings == [
                "The output folder is temporary. macOS may delete the frames"
            ])
    }

    @Test("When the scene changes halfway, exactly the older frames are listed")
    func sceneChanges() async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let scene = home.appending(path: "shot.blend")
        try Data("one".utf8).write(to: scene)
        let missing = home.appending(path: "gone.png").path
        mac.state.withLock { $0.hold = .queuePaused }
        let engine = try engine()
        let job = try await engine.add(request("shot"))
        func details() async throws -> JobReport.Details.Scene? {
            try await engine.report(try #require(try store.job(job.id)), isDetailed: true) { _ in "" }
                .details?.scene
        }
        let first = PretendWorker(files: [scene.path, missing])
        _ = await JobRun(job.id, store: store, worker: first).run { await first.rendered.count >= 2 }
        #expect(try await details()?.changedAt == nil)
        #expect(try await details()?.uncheckedFiles == 1)
        try await Task.sleep(for: .milliseconds(20))
        try Data("two".utf8).write(to: scene)
        #expect(try await details()?.changedAt != nil, "it changed since it was loaded")
        #expect(try await details()?.olderFrames == nil)
        #expect(await run(job.id, PretendWorker(files: [scene.path, missing])) == .finished)
        #expect(try await details()?.olderFrames == FrameSet([1, 2]))
        #expect(
            try store.events(of: job.id).contains {
                $0.text == "The scene has changed since it was loaded last"
            })
    }

    @Test("The log says what failed, what is tried, and what came out")
    func log() async throws {
        defer { remove() }
        let job = try store.add(request("shot") { $0.frames = FrameSet([1, 2]) }, at: Date())
        let worker = PretendWorker()
        await worker.on(1, .crash)
        await worker.always(2, .fail("Out of memory"))
        _ = await run(job.id, worker)
        let lines = try store.events(of: job.id).map(\.text)
        #expect(lines[0] == "Frame 1 failed: The render program crashed with signal 11. Retry 1 of 3")
        #expect(lines[1].wholeMatch(of: /Frame 1 finished in [\d.]+ s, \d+ bytes/) != nil)
        #expect(lines.last == "Frame 2 failed: Out of memory. No retries left. The frame is set aside")
        #expect(lines.count == 6)
    }
}
