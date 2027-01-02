import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import SQLite3
import Testing

@testable import BullpenService

/// A job whose every step takes as long as a test wants.
private actor SlowJob: Performance {
    let frame = Gate()
    let closing = Gate()
    private let counter: Counter
    private let name: String
    private let outcome: JobRun.Outcome?
    private let isMeasured: Bool
    private let staysLoaded: Bool
    private(set) var runs = 0
    private(set) var isLoaded = false
    private(set) var isInterrupted = false
    nonisolated var current: JobRun.Current? { nil }

    /// Ends with `outcome`, or when it is done. With `isMeasured`, the tests' own process stands for its program.
    init(
        _ name: String, _ counter: Counter, outcome: JobRun.Outcome? = nil, isMeasured: Bool = false,
        staysLoaded: Bool = true
    ) {
        self.isMeasured = isMeasured
        self.staysLoaded = staysLoaded
        self.name = name
        self.counter = counter
        self.outcome = outcome
    }

    func run(
        willRun: @escaping ChildProcess.WillRun, shouldPause: @escaping @Sendable () async -> Bool
    ) async -> JobRun.Outcome {
        runs += 1
        if await shouldPause() { return .paused }
        if isMeasured, !isLoaded { try? willRun(getpid()) }
        isLoaded = true
        counter.begin(name)
        await frame.wait()
        counter.end()
        isLoaded = staysLoaded
        if isInterrupted { return .interrupted }
        if let outcome { return outcome }
        return await shouldPause() ? .paused : .finished
    }
    func close() async {
        await closing.wait()
        isLoaded = false
    }
    /// The program needs a moment to go. A test opens `frame` when it is gone.
    func interrupt() { isInterrupted = true }
}

/// People and the scheduler can want something new at any moment, also while a program is starting or closing.
@Suite("Changing your mind at any moment", .timeLimit(.minutes(1)))
struct ChangeOfMindTests {
    private let home: URL
    private let store: Store
    private let mac = PretendMac()
    private let counter = Counter()

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        store = try Store(folder: home)
    }
    private func remove() { try? FileManager.default.removeItem(at: home) }

    private func request(
        _ name: String, _ change: (inout JobRecord.Request) -> Void = { _ in }
    ) throws -> JobRecord.Request {
        var request = JobRecord.Request(
            name: name, command: ["blender", "-b", "shot.blend", "-a"], directory: "/", environment: [:],
            sender: Sender(name: "Script"),
            frames: try FrameSet(parsing: "1-3"), workload: .gpu, memoryBytes: 1 << 30,
            expectedSeconds: 7200, waitsFor: [], allowPauses: true)
        change(&request)
        return request
    }

    private func slow(_ name: String, outcome: JobRun.Outcome? = nil) -> SlowJob {
        SlowJob(name, counter, outcome: outcome)
    }

    /// Hands out the jobs by name.
    private func engine(_ jobs: [String: SlowJob]) throws -> Engine {
        try Engine(store: store, mac: mac) { job in
            guard let made = jobs[job.request.name] else { throw NeverHappened(what: job.request.name) }
            return made
        }
    }

    private func state(_ id: JobID) throws -> JobRecord.State? { try store.job(id)?.state }

    /// Lets everything end, so that no test leaves a task behind.
    private func finish(_ jobs: SlowJob...) async {
        for job in jobs {
            await job.frame.open()
            await job.closing.open()
        }
    }

    @Test("Cancelled while its program starts, it never runs")
    func cancelWhileStarting() async throws {
        defer { remove() }
        let staging = Gate()
        let shot = slow("shot")
        let next = slow("next")
        await shot.closing.open()
        let engine = try Engine(store: store, mac: mac) { job in
            if job.request.name == "next" { return next }
            await staging.wait()
            return shot
        }
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it starts") { await staging.reached == 1 }
        try await engine.cancel(job.id)
        _ = try await engine.add(try request("next"))
        try await settle()
        #expect(await next.runs == 0, "the first one still has its place")
        await staging.open()
        try await waitUntil("the next one runs") { await next.runs == 1 }
        #expect(await shot.runs == 0)
        #expect(try state(job.id) == .cancelled)
        await finish(next)
    }

    @Test("A cancelled job keeps its place until its program is really gone")
    func cancelledStillCounts() async throws {
        defer { remove() }
        let shot = slow("shot")
        let next = slow("next")
        let engine = try engine(["shot": shot, "next": next])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        try await engine.cancel(job.id)
        let waiting = try await engine.add(try request("next") { $0.waitsFor = [job.id] })
        #expect(try state(job.id) == .cancelled)
        #expect(await engine.state(of: try #require(try store.job(job.id))).state == .cancelled)
        try await settle()
        #expect(await next.runs == 0, "the GPU is still in use")
        await shot.frame.open()
        try await settle()
        #expect(await next.runs == 0, "its program is still closing")
        await shot.closing.open()
        try await waitUntil("the next one runs") { await next.runs == 1 }
        #expect(counter.most == 1)
        #expect(try state(waiting.id) == .rendering)
        await finish(next)
    }

    @Test("A pause is in the log once")
    func pauseIsNotedOnce() async throws {
        defer { remove() }
        let shot = slow("shot")
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        try await engine.pause(job.id)
        await shot.frame.open()
        try await waitUntil("it closes") { await shot.closing.reached == 1 }
        await shot.closing.open()
        try await waitUntil("it is gone") {
            let paused = try #require(try store.job(job.id))
            return await engine.state(of: paused).state == .paused
        }
        #expect(try state(job.id) == .paused)
        #expect(try store.events(of: job.id).map(\.text) == ["Added by Script", "Started", "Paused"])
    }

    @Test("A pause that couldn't be written down at first still gets into the log")
    func pauseIsNotedLater() async throws {
        defer { remove() }
        let shot = slow("shot")
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        try await engine.pause(job.id)
        var file: OpaquePointer?
        #expect(sqlite3_open(home.appending(path: "bullpen.sqlite").path, &file) == SQLITE_OK)
        defer { sqlite3_close(file) }
        let refuse = "CREATE TRIGGER refuse BEFORE INSERT ON event BEGIN SELECT RAISE(ABORT, 'no'); END"
        #expect(sqlite3_exec(file, refuse, nil, nil, nil) == SQLITE_OK)
        await shot.frame.open()
        try await waitUntil("it closes") { await shot.closing.reached == 1 }
        #expect(sqlite3_exec(file, "DROP TRIGGER refuse", nil, nil, nil) == SQLITE_OK)
        await shot.closing.open()
        try await waitUntil("it is in the log") { try store.events(of: job.id).last?.text == "Paused" }
    }

    @Test("The log says it when somebody pauses a job that stands still already")
    func pauseWhileStandingStill() async throws {
        defer { remove() }
        let shot = slow("shot")
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        mac.state.withLock { $0.hold = .queuePaused }
        await engine.decide()
        await finish(shot)
        try await waitUntil("it stands still") {
            try store.events(of: job.id).last?.text == "Paused"
        }
        try await engine.pause(job.id)
        try await waitUntil("it is gone") {
            let paused = try #require(try store.job(job.id))
            return await engine.state(of: paused).state == .paused
        }
        #expect(
            try store.events(of: job.id).map(\.text) == ["Added by Script", "Started", "Paused", "Paused"])
    }

    @Test("What a person asks for while the program closes is what happens", arguments: ["cancel", "resume"])
    func whileClosing(_ wish: String) async throws {
        defer { remove() }
        let shot = slow("shot")
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        try await engine.pause(job.id)
        await shot.frame.open()
        try await waitUntil("it closes") { await shot.closing.reached == 1 }
        if wish == "cancel" { try await engine.cancel(job.id) } else { try await engine.resume(job.id) }
        await shot.closing.open()
        if wish == "cancel" {
            try await waitUntil("it is gone") { await !engine.isBusy }
            #expect(try state(job.id) == .cancelled)
        } else {
            try await waitUntil("it finishes") { try state(job.id) == .finished }
        }
    }

    @Test("Paused and resumed within one frame, it just goes on")
    func resumeBeforeTheFrameEnds() async throws {
        defer { remove() }
        let shot = slow("shot")
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        try await engine.pause(job.id)
        #expect(
            await engine.state(of: try #require(try store.job(job.id))).reason == "Pausing after this frame")
        try await engine.resume(job.id)
        #expect(try state(job.id) == .rendering)
        await finish(shot)
        try await waitUntil("it finishes") { try state(job.id) == .finished }
        #expect(await shot.runs == 1)
    }

    @Test("Resumed while a cancel still ends the program, it starts over instead of failing")
    func resumeWhileCancelling() async throws {
        defer { remove() }
        let first = slow("shot")
        let second = slow("shot")
        let made = Shared(0)
        let engine = try Engine(store: store, mac: mac) { _ in
            made.withLock {
                $0 += 1
                return $0
            } == 1 ? first : second
        }
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await first.frame.reached == 1 }
        try await engine.cancel(job.id)
        try await waitUntil("it hears about it") { await first.isInterrupted }
        try await engine.resume(job.id)
        #expect(await second.runs == 0)
        await finish(first)
        try await waitUntil("it renders again") { await second.frame.reached == 1 }
        #expect(counter.most == 1)
        await finish(second)
        try await waitUntil("it finishes") { try state(job.id) == .finished }
    }

    @Test(
        "Paused before it finds out what stops it, a job stays paused",
        arguments: [
            JobRun.Outcome.blocked("The drive isn't connected"), .needsApproval, .interrupted,
        ])
    func pauseWins(_ outcome: JobRun.Outcome) async throws {
        defer { remove() }
        let shot = slow("shot", outcome: outcome)
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        try await engine.pause(job.id)
        await finish(shot)
        try await settle()
        #expect(try state(job.id) == .paused)
        #expect(await shot.runs == 1)
    }

    @Test(
        "Approved or cancelled before it asks for approval, it doesn't ask", arguments: ["approve", "cancel"])
    func beforeApproval(_ wish: String) async throws {
        defer { remove() }
        let shot = slow("shot", outcome: .needsApproval)
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        if wish == "approve" { try await engine.approve(job.id) } else { try await engine.cancel(job.id) }
        await finish(shot)
        if wish == "approve" {
            try await waitUntil("it goes on") { await shot.runs > 1 }
            try await engine.cancel(job.id)
        } else {
            try await waitUntil("it is gone") { await !engine.isBusy }
            #expect(try state(job.id) == .cancelled)
        }
    }

    @Test(
        "Stopped while it stands still for another job, it closes its program and doesn't start again",
        arguments: ["pause", "cancel"])
    func onABreak(_ wish: String) async throws {
        defer { remove() }
        let long = slow("long")
        let urgent = slow("urgent")
        await urgent.closing.open()
        let later = slow("long")
        await finish(later)
        let made = Shared(0)
        let engine = try Engine(store: store, mac: mac) { job in
            if job.request.name == "urgent" { return urgent }
            return made.withLock {
                $0 += 1
                return $0
            } == 1 ? long : later
        }
        let job = try await engine.add(try request("long"))
        try await waitUntil("it renders") { await long.frame.reached == 1 }
        _ = try await engine.add(try request("urgent"), placement: .first)
        await long.frame.open()
        try await waitUntil("the urgent one renders") { await urgent.frame.reached == 1 }
        #expect(await engine.state(of: try #require(try store.job(job.id))).state == .pausedForJob)
        let before = await long.runs
        if wish == "pause" { try await engine.pause(job.id) } else { try await engine.cancel(job.id) }
        try await waitUntil("it closes") { await long.closing.reached == 1 }
        // The place is free now, and its program is still closing.
        await urgent.frame.open()
        try await settle()
        #expect(await long.runs == before)
        await long.closing.open()
        try await waitUntil("nothing runs") { await !long.isLoaded }
        try await settle()
        #expect(try state(job.id) == (wish == "pause" ? .paused : .cancelled))
        #expect(await long.runs == before)
        // It can come back later.
        try await engine.resume(job.id)
        try await waitUntil("it finishes") { try state(job.id) == .finished }
    }

    @Test("When memory is short, the program that stands still closes, and only then the other one starts")
    func closesForMemory() async throws {
        defer { remove() }
        let long = SlowJob("long", counter, isMeasured: true)
        let big = slow("big")
        await big.closing.open()
        let engine = try engine(["long": long, "big": big])
        mac.state.withLock { $0.free = 60 << 30 }
        let job = try await engine.add(try request("long") { $0.memoryBytes = 40 << 30 })
        try await waitUntil("it renders") { await long.frame.reached == 1 }
        mac.state.withLock {
            $0.free = 20 << 30
            $0.memory = 40 << 30
        }
        await engine.decide()
        _ = try await engine.add(try request("big") { $0.memoryBytes = 40 << 30 }, placement: .first)
        await long.frame.open()
        try await waitUntil("it closes") { await long.closing.reached == 1 }
        #expect(await engine.state(of: try #require(try store.job(job.id))).state == .pausedForJob)
        #expect(await big.runs == 0)
        mac.state.withLock { $0.free = 60 << 30 }
        await long.closing.open()
        try await waitUntil("the other one runs") { await big.runs == 1 }
        #expect(counter.most == 1)
        await finish(big)
        try await waitUntil("both finished") { try store.queue().isEmpty }
    }

    @Test("Memory that a job gave back between two programs isn't promised to another job")
    func memoryBetweenPrograms() async throws {
        defer { remove() }
        let long = SlowJob("long", counter, isMeasured: true)
        let big = slow("big")
        let engine = try engine(["long": long, "big": big])
        func set(free: Int64, held: Int64) {
            mac.state.withLock {
                $0.free = free << 30
                $0.memory = held << 30
            }
        }
        set(free: 120, held: 1)
        _ = try await engine.add(try request("long") { $0.memoryBytes = 60 << 30 })
        try await waitUntil("it renders") { await long.frame.reached == 1 }
        set(free: 60, held: 60)
        await engine.decide()
        // The next program of the same job has just started, and will take as much again.
        set(free: 119, held: 1)
        let waiting = try await engine.add(
            try request("big") {
                $0.memoryBytes = 80 << 30
                $0.workload = .cpu
            })
        try await settle()
        #expect(try state(waiting.id) == .waiting)
        #expect(await big.runs == 0)
        await finish(long, big)
        try await waitUntil("both finish") { try store.queue().isEmpty }
    }

    @Test("A job that stands still without a program needs all of its memory again")
    func memoryAfterABreak() async throws {
        defer { remove() }
        let long = SlowJob("long", counter, isMeasured: true, staysLoaded: false)
        let big = slow("big")
        let engine = try engine(["long": long, "big": big])
        mac.state.withLock { $0.free = 120 << 30 }
        let job = try await engine.add(try request("long") { $0.memoryBytes = 60 << 30 })
        try await waitUntil("it renders") { await long.frame.reached == 1 }
        mac.state.withLock {
            $0.free = 60 << 30
            $0.memory = 60 << 30
        }
        await engine.decide()
        _ = try await engine.add(
            try request("big") {
                $0.memoryBytes = 100 << 30
                $0.workload = .cpu
            }, placement: .first)
        await long.frame.open()
        try await waitUntil("it stands still") {
            await engine.state(of: try #require(try store.job(job.id))).state == .pausedForJob
        }
        mac.state.withLock { $0.free = 120 << 30 }
        await engine.decide()
        try await waitUntil("the big one runs") { await big.runs == 1 }
        mac.state.withLock { $0.free = 20 << 30 }
        for _ in 0..<10 { await engine.decide() }
        #expect(await long.runs == 1, "there are 20 GB free, and it needs 60")
        #expect(await engine.state(of: try #require(try store.job(job.id))).state == .pausedForJob)
        await finish(big)
        try await waitUntil("the big one is done") { try store.queue().count == 1 }
        mac.state.withLock { $0.free = 120 << 30 }
        await engine.decide()
        await finish(long)
        try await waitUntil("both finish") { try store.queue().isEmpty }
    }

    @Test("A job placed right behind another never starts before it, also when the other one is paused")
    func behindOneThatStandsStill() async throws {
        defer { remove() }
        let one = slow("one")
        let two = slow("two")
        let engine = try engine(["one": one, "two": two])
        mac.state.withLock { $0.hold = .queuePaused }
        let first = try await engine.add(try request("one"))
        try await engine.pause(first.id)
        let second = try await engine.add(try request("two"), placement: .byHand(.after(first.id)))
        mac.state.withLock { $0.hold = nil }
        await engine.decide()
        try await settle()
        #expect(await two.runs == 0)
        #expect(await engine.state(of: second).reason?.contains("one") == true)
        try await engine.cancel(first.id)
        try await waitUntil("it starts") { await two.runs == 1 }
        await finish(two)
        try await waitUntil("it finishes") { try store.queue().isEmpty }
    }

    @Test("A script that ends in the same moment as it reaches a checkpoint is over")
    func endWhileAsking() async throws {
        defer { remove() }
        let engine = try engine([:])
        // Each round waits for the disk several times, and a slow Mac has a minute for all of them.
        let nights = ProcessInfo.processInfo.environment["BULLPEN_NIGHTS"].flatMap { Int($0) } ?? 0
        for round in 0..<max(60, nights / 20) {
            mac.state.withLock { $0.freeDisk = nil }
            let (id, turn) = try await engine.turn(
                try request("script") {
                    $0.isTurn = true
                    $0.folder = "/out"
                }, caller: nil)
            #expect(await turn.itsTurn())
            // From here on nothing gets its place back.
            mac.state.withLock { $0.freeDisk = 1 }
            let asking = Task { try await engine.checkpoint(id) == true }
            for _ in 0..<(round % 12) { await Task.yield() }
            await engine.endTurn(id, .finished)
            _ = try await asking.value
            try await waitUntil("round \(round) is on record") { try state(id) == .finished }
        }
    }

    @Test("What the Mac looked like before a program closed doesn't decide what starts after it")
    func readingFromBefore() async throws {
        defer { remove() }
        let long = SlowJob("long", counter, isMeasured: true)
        let big = slow("big")
        let engine = try engine(["long": long, "big": big])
        mac.state.withLock { $0.free = 120 << 30 }
        _ = try await engine.add(try request("long") { $0.memoryBytes = 40 << 30 })
        try await waitUntil("it renders") { await long.frame.reached == 1 }
        mac.state.withLock {
            $0.free = 80 << 30
            $0.memory = 40 << 30
        }
        await engine.decide()
        _ = try await engine.add(
            try request("big") {
                $0.memoryBytes = 100 << 30
                $0.workload = .cpu
            }, placement: .first)
        await long.frame.open()
        try await waitUntil("it closes") { await long.closing.reached == 1 }
        // The program closes while this is being read.
        let reading = Gate()
        mac.state.withLock { $0.slow = reading }
        let looking = Task { await engine.decide() }
        try await waitUntil("the Mac is being read") { await reading.reached == 1 }
        await long.closing.open()
        try await waitUntil("it closed") { await !long.isLoaded }
        try await settle()
        mac.state.withLock {
            $0.slow = nil
            $0.free = 120 << 30
        }
        await reading.open()
        await looking.value
        try await waitUntil("the big one runs") { await big.runs == 1 }
        #expect(await long.runs == 1, "there was no room for it")
        await finish(big)
        try await waitUntil("both finish") { try store.queue().isEmpty }
    }

    @Test("The most memory a job has used is remembered for next time")
    func remembersMemory() async throws {
        defer { remove() }
        let me = try #require(ProcessTable.identity(of: getpid()))
        let engine = try engine([:])
        let (id, turn) = try await engine.turn(
            try request("script") {
                $0.isTurn = true
                $0.memoryBytes = nil
            }, caller: me)
        #expect(await turn.itsTurn())
        #expect(try store.withPrograms().map(\.id) == [id], "a restart has to know that the script runs")
        for memory: Int64 in [5 << 30, 7 << 30, 6 << 30] {
            mac.state.withLock { $0.memory = memory }
            await engine.decide()
        }
        #expect(try store.job(id)?.findings.memoryBytes == 7 << 30)
        await engine.endTurn(id, .finished)
        try await waitUntil("it is over") { try store.withPrograms().isEmpty }
    }

    @Test("What the sender says a job needs is kept free as long as its script runs")
    func givenMemory() async throws {
        defer { remove() }
        let me = try #require(ProcessTable.identity(of: getpid()))
        let engine = try engine([:])
        func turn(_ name: String, _ memory: Int64) async throws -> (JobID, TurnRun) {
            try await engine.turn(
                try request(name) {
                    ($0.command, $0.workload, $0.isTurn) = (["./\(name).sh"], .cpu, true)
                    $0.memoryBytes = memory << 30
                }, caller: me
            )
        }
        func need(_ id: JobID) throws -> Int64? { try store.job(id)?.memoryNeed.map { $0 >> 30 } }
        // While it builds its scene, a script uses little.
        mac.state.withLock { ($0.free, $0.memory) = (30 << 30, 1 << 30) }
        let (first, run) = try await turn("render", 18)
        #expect(await run.itsTurn())
        func measured(_ id: JobID, _ memory: Int64) async throws -> Bool {
            await engine.decide()
            return try store.job(id)?.findings.memoryBytes == memory << 30
        }
        try await waitUntil("it is measured") { try await measured(first, 1) }
        let (other, _) = try await turn("other", 10)
        #expect(try state(other) == .waiting, "the first one is about to use the memory")
        let record = try #require(try store.job(first))
        #expect(
            try await engine.report(record) { _ in "" }.memoryNeeded == 18 << 30,
            "and not what it uses so far")
        await engine.endTurn(first, .failed("It broke"))
        try await waitUntil("the other one runs") { try state(other) == .rendering }
        await engine.endTurn(other, .finished)

        // The next one can be another scene, so an earlier run doesn't count for less than what its sender says.
        mac.state.withLock { $0.memory = 20 << 30 }
        let (second, again) = try await turn("render", 18)
        #expect(await again.itsTurn())
        try await waitUntil("it is measured") { try await measured(second, 20) }
        #expect(try need(second) == 20, "it uses more than its sender said")
        await engine.endTurn(second, .finished)
        try await waitUntil("it is over") { try store.queue().isEmpty }
        let (third, _) = try await turn("render", 4)
        #expect(try need(third) == 4, "what an earlier one used doesn't lock it out")
        await engine.endTurn(third, .finished)
    }

    @Test("A script cancelled at a checkpoint keeps its place until it has stopped")
    func cancelAtCheckpoint() async throws {
        defer { remove() }
        let urgent = slow("urgent")
        let next = slow("next")
        await urgent.closing.open()
        let engine = try engine(["urgent": urgent, "next": next])
        let (id, turn) = try await engine.turn(try request("script") { $0.isTurn = true }, caller: nil)
        #expect(await turn.itsTurn())
        _ = try await engine.add(try request("urgent"), placement: .first)
        let pausing = Task { try await engine.checkpoint(id) == true }
        try await waitUntil("the urgent one renders") { await urgent.frame.reached == 1 }
        try await engine.cancel(id)
        #expect(try await pausing.value == false)
        _ = try await engine.add(try request("next"))
        await urgent.frame.open()
        try await settle()
        #expect(await next.runs == 0, "the script may be cleaning up on the GPU")
        await engine.endTurn(id, .failed("The script ended with code 1"))
        try await waitUntil("the next one runs") { await next.runs == 1 }
        #expect(try state(id) == .cancelled)
        await finish(next)
    }

    @Test("Resuming a failed job gives its failed frames another chance")
    func resumeFailed() async throws {
        defer { remove() }
        let shot = slow("shot", outcome: .failed("Frame 2 failed on every retry"))
        await finish(shot)
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it failed") { try state(job.id) == .failed }
        for (frame, state) in [(1, FrameRecord.State.done), (2, .failed)] {
            try store.record(
                FrameRecord(
                    job: job.id, frame: frame, state: state, files: state == .done ? ["1.png"] : [],
                    attempts: 1,
                    at: Date()))
        }
        try await engine.resume(job.id)
        try await waitUntil("it ran again") { await shot.runs == 2 }
        #expect(try store.frames(of: job.id).map(\.frame) == [1])
    }

    @Test("Approving the test frames starts the rest")
    func approve() async throws {
        defer { remove() }
        let shot = slow("shot", outcome: .needsApproval)
        await finish(shot)
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it asks") { try state(job.id) == .needsApproval }
        try await settle()
        #expect(await shot.runs == 1)
        try await engine.approve(job.id)
        try await waitUntil("it goes on") { await shot.runs > 1 }
        try await engine.cancel(job.id)
    }

    @Test(
        "A job waits for another one that is paused, blocked or needs approval",
        arguments: [
            JobRun.Outcome.needsApproval, .blocked("The drive isn't connected"),
            .inTheWay("1.png already exists"),
        ])
    func dependsOnOneThatStandsStill(_ outcome: JobRun.Outcome) async throws {
        defer { remove() }
        let render = slow("render", outcome: outcome)
        let export = slow("export")
        await finish(render)
        let engine = try engine(["render": render, "export": export])
        let first = try await engine.add(try request("render"))
        try await waitUntil("it stands still") { await render.closing.reached == 1 }
        let second = try await engine.add(try request("export") { $0.waitsFor = [first.id] })
        try await settle()
        #expect(await export.runs == 0)
        #expect(await engine.state(of: second).reason == "Waiting for render")
        try await engine.cancel(first.id)
        try await waitUntil("it starts") { await export.runs == 1 }
        await finish(export)
    }

    @Test("A job whose end can't be written down isn't forgotten")
    func endNotWritten() async throws {
        defer { remove() }
        let shot = slow("shot")
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot"))
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        var other: OpaquePointer?
        sqlite3_open(home.appending(path: "bullpen.sqlite").path, &other)
        #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        await finish(shot)
        // Longer than the queue file waits for a lock.
        try await Task.sleep(for: .seconds(6))
        sqlite3_exec(other, "ROLLBACK", nil, nil, nil)
        sqlite3_close(other)
        await engine.decide()
        try await waitUntil("it is on record") { try state(job.id) == .finished }
        #expect(await !engine.isBusy)
        #expect(await shot.runs == 1)
    }

    @Test("A command that runs as one piece can't be paused, and says so")
    func wholeCommand() async throws {
        defer { remove() }
        let export = slow("export")
        let engine = try engine(["export": export])
        let job = try await engine.add(try request("export") { $0.command = ["ffmpeg"] })
        try await waitUntil("it runs") { await export.frame.reached == 1 }
        let refusal = await #expect(throws: Engine.Refusal.self) { try await engine.pause(job.id) }
        #expect(
            refusal?.description == "export can't pause, because it runs as one piece. It can be cancelled")
        #expect(try state(job.id) == .rendering)
        await finish(export)
        try await waitUntil("it finishes") { try state(job.id) == .finished }
    }

    @Test("A job stands still while its drive has less room than the limit")
    func lowDisk() async throws {
        defer { remove() }
        let shot = slow("shot")
        let engine = try engine(["shot": shot])
        let job = try await engine.add(try request("shot") { $0.folder = "/out" })
        try await waitUntil("it renders") { await shot.frame.reached == 1 }
        mac.state.withLock { $0.freeDisk = 1_000_000_000 }
        await shot.frame.open()
        try await waitUntil("it stands still") {
            await engine.state(of: try #require(try store.job(job.id))).state == .paused
        }
        await engine.decide()
        #expect(await shot.runs == 1)
        mac.state.withLock { $0.freeDisk = 100_000_000_000 }
        await engine.decide()
        await finish(shot)
        try await waitUntil("it finishes") { try state(job.id) == .finished }
    }

    // MARK: Restarts

    private let program = ProcessIdentity(pid: 4242, startedAt: 1)

    /// A job that rendered when the service died.
    private func leaveBehind(_ change: (inout JobRecord.Request) -> Void = { _ in }) throws -> JobID {
        let job = try store.add(try request("old", change), at: Date())
        try store.change(job.id) {
            $0.state = .rendering
            $0.findings.program = program
        }
        mac.state.withLock { $0.stillRunning = [program] }
        return job.id
    }

    @Test(
        "Cancelling a job stops the program that is left from before the restart, and its place stays taken until then"
    )
    func cancelLeftOver() async throws {
        defer { remove() }
        let old = try leaveBehind()
        let next = slow("next")
        let stopping = Gate()
        let stopped = Shared([ProcessIdentity]())
        let engine = try Engine(
            store: store, mac: mac,
            stopLeftOver: { program in
                stopped.withLock { $0.append(program) }
                await stopping.wait()
            }, stage: { _ in next })
        _ = try await engine.add(try request("next"))
        try await engine.cancel(old)
        try await waitUntil("it is asked to stop") { await stopping.reached == 1 }
        #expect(stopped.withLock { $0 } == [program])
        try await settle()
        #expect(await next.runs == 0)
        mac.state.withLock { $0.stillRunning = [] }
        await stopping.open()
        try await waitUntil("the next one runs") { await next.runs == 1 }
        #expect(try state(old) == .cancelled)
        #expect(try store.withPrograms().isEmpty)
        await finish(next)
    }

    @Test("A cancel that the service didn't live to finish goes on after the restart")
    func cancelAcrossRestart() async throws {
        defer { remove() }
        let old = try leaveBehind()
        try store.change(old) { $0.state = .cancelled }
        let stopped = Shared([ProcessIdentity]())
        let engine = try Engine(
            store: store, mac: mac, stopLeftOver: { program in stopped.withLock { $0.append(program) } },
            stage: { _ in throw NeverHappened(what: "it started") })
        try await waitUntil("it is stopped") { stopped.withLock { $0 } == [program] }
        #expect(await engine.isBusy)
    }

    @Test(
        "A script that still runs after a restart keeps its turn, and the next one waits until it is really gone"
    )
    func leftOverTurn() async throws {
        defer { remove() }
        let old = try leaveBehind {
            $0.isTurn = true
            $0.frames = nil
        }
        let next = slow("next")
        let stopped = Shared(false)
        let now = Shared(Date())
        let engine = try Engine(
            store: store, mac: mac, clock: { now.withLock { $0 } },
            stopLeftOver: { _ in stopped.withLock { $0 = true } },
            stage: { _ in next })
        #expect(try state(old) == .rendering)
        _ = try await engine.add(try request("next"))
        try await settle()
        #expect(await next.runs == 0)
        #expect(!stopped.withLock { $0 }, "the script isn't Bullpen's to stop")
        mac.state.withLock { $0.stillRunning = [] }
        await engine.decide()
        #expect(try state(old) == .rendering, "its caller may still say how it ended")
        now.withLock { $0 += 6 }
        await engine.decide()
        #expect(try state(old) == .failed)
        try await waitUntil("the next one runs") { await next.runs == 1 }
        await finish(next)
    }

    @Test(
        "A whole command isn't run a second time after the service restarted, however often, unless the Mac did too"
    )
    func leftOverCommand() async throws {
        defer { remove() }
        for (macRestarted, expected) in [(false, JobRecord.State.paused), (true, .finished)] {
            let old = try leaveBehind { $0.command = ["ffmpeg"] }
            if macRestarted {
                try store.change(old) { $0.findings.program?.session = "before" }
                mac.state.withLock { $0.stillRunning = [] }
            }
            let again = slow("old")
            await finish(again)
            // It restarts twice while the command runs.
            _ = try engine(["old": again])
            let engine = try engine(["old": again])
            await engine.decide()
            if !macRestarted { #expect(await again.runs == 0) }
            mac.state.withLock { $0.stillRunning = [] }
            await engine.decide()
            try await waitUntil("it is decided") { try state(old) == expected }
            #expect(await again.runs == (macRestarted ? 1 : 0))
            #expect(try store.job(old)?.reason?.contains("can't tell") == (macRestarted ? nil : true))
            try await engine.cancel(old)
        }
    }

    @Test("A program is on record before it runs")
    func onRecordFirst() async throws {
        defer { remove() }
        let store = store
        let folder = home
        let engine = try Engine(store: store, mac: mac) { _ in
            CommandRun(
                .init(
                    command: ["/bin/sleep", "20"], directory: "/", environment: [:],
                    log: folder.appending(path: "log").path), pauseBeforeRetry: .zero)
        }
        let job = try await engine.add(try request("export") { $0.command = ["sleep"] })
        try await waitUntil("it is on record") { try store.job(job.id)?.findings.program != nil }
        let program = try #require(try store.job(job.id)?.findings.program)
        #expect(ProcessTable.identity(of: program.pid) == program)
        try await engine.cancel(job.id)
        try await waitUntil("it is gone") { await !engine.isBusy }
        #expect(ProcessTable.identity(of: program.pid) != program)
        #expect(try store.job(job.id)?.findings.program == nil)
        #expect(try state(job.id) == .cancelled)
    }

    // MARK: Trial frames and quick jobs

    @Test("A trial is one frame long, and the long render goes on right after it")
    func oneTrialFrame() async throws {
        defer { remove() }
        let long = slow("long")
        let unknown = PretendJob("unknown", frames: 3, isHeld: true, counter: counter)
        let engine = try Engine(store: store, mac: mac) {
            $0.request.name == "long" ? long as any Performance : unknown
        }
        let host = try await engine.add(try request("long"))
        try await waitUntil("it renders") { await long.frame.reached == 1 }
        let job = try await engine.add(try request("unknown") { $0.expectedSeconds = nil })
        await long.frame.open()
        await unknown.finishFrame()
        try await waitUntil("the trial is over") { await unknown.closed == 1 }
        // Its record says now how long a frame takes.
        #expect(try state(job.id) != .finished)
        try await engine.cancel(job.id)
        await finish(long)
        try await waitUntil("the long one finishes") { try state(host.id) == .finished }
        #expect(counter.most == 1)
    }

    @Test("After a trial frame, the files of the job are looked at again when it really starts")
    func filesAfterTrial() async throws {
        defer { remove() }
        func save(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: home.appending(path: name))
        }
        func changes(of id: JobID) throws -> [String] {
            try store.events(of: id).filter { $0.kind == .changed }.map(\.text)
        }
        let names = ["look.py", "colors.json", "size.json", "same.json"]
        for name in names { try save(name, "1") }
        let inputs = try await Inputs.of([], in: "/", named: names.map { home.appending(path: $0).path })
        let long = PretendJob("long", frames: 2, isHeld: true, counter: counter)
        let unknown = SlowJob("unknown", counter, isMeasured: true)
        let engine = try Engine(store: store, mac: mac) {
            $0.request.name == "long" ? long as any Performance : unknown
        }
        _ = try await engine.add(try request("long"))
        await long.frameBegins()
        let job = try await engine.add(
            try request("unknown") { ($0.expectedSeconds, $0.inputs) = (nil, inputs) })
        try save("look.py", "22")
        try save("size.json", "22")
        await long.finishFrame()
        try await waitUntil("the trial frame renders") { await unknown.frame.reached == 1 }
        let atTrial = [
            "look.py was saved again while the job was waiting",
            "size.json was saved again while the job was waiting",
        ]
        #expect(try changes(of: job.id) == atTrial)
        // Long enough to wait for the other render.
        _ = try store.change(job.id) { $0.findings.pastSeconds = 7200 }
        await unknown.frame.open()
        await unknown.closing.open()
        await long.frameBegins()
        #expect(try state(job.id) == .waiting)

        try save("size.json", "333")
        try FileManager.default.removeItem(at: home.appending(path: "colors.json"))
        await long.finishFrame()
        try await waitUntil("it finished") { try state(job.id) == .finished }
        #expect(
            try changes(of: job.id) == atTrial + [
                "size.json was saved again while the job was waiting",
                "colors.json was no longer there when the job started",
            ])
        let found = try #require(try store.job(job.id)?.findings.filesChanged)
        #expect(Set(found.map(\.name)) == ["look.py", "size.json", "colors.json"] && found.count == 3)

        // From here on it has started, so nothing is compared with the day it was added.
        try save("same.json", "22")
        try store.keep(await Inputs.changes(since: inputs), of: job.id, at: Date())
        #expect(try store.job(job.id)?.findings.filesChanged == found)
    }

    @Test("A drive that doesn't answer is mentioned once, at the trial frame or at the start")
    func unknownAfterTrial() throws {
        defer { remove() }
        let input = InputFile(file: "/a/shot.blend", bytes: 1, modifiedAt: Date(), inode: 1)
        let id = try store.add(try request("unknown") { $0.inputs = [input] }, at: Date()).id
        for isTrial in [true, true, false] {
            try store.keep(Inputs.Found(unknown: [input.file]), of: id, isTrial: isTrial, at: Date())
        }
        #expect(
            try store.events(of: id).map(\.text).filter { $0.contains("shot.blend") }
                == ["Bullpen couldn't check whether shot.blend was saved again"])
    }

    @Test("Quick jobs hold up a long render only for their share of an hour")
    func quickShare() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let jobs = [
            "long": PretendJob("long", frames: 9, isHeld: true, counter: counter), "one": quick("one"),
            "two": quick("two"),
        ]
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        let engine = try Engine(store: store, mac: mac, clock: clock) { job in
            jobs[job.request.name]!
        }
        let long = try #require(jobs["long"])
        _ = try await engine.add(try request("long"))
        await long.frameBegins()
        _ = try await engine.add(try request("one") { $0.expectedSeconds = 60 })
        await long.finishFrame()
        await jobs["one"]!.frameBegins()
        // It takes much longer than it said, and uses up the whole share.
        time.withLock { $0 += 11 * 60 }
        await jobs["one"]!.finishFrame()
        await long.frameBegins()
        let second = try await engine.add(try request("two") { $0.expectedSeconds = 60 })
        await long.finishFrame()
        await long.frameBegins()
        #expect(try state(second.id) == .waiting)
        // An hour later there is a new share.
        time.withLock { $0 += 61 * 60 }
        await engine.decide()
        await long.finishFrame()
        await jobs["two"]!.finishFrame()
        try await waitUntil("it finished") { try state(second.id) == .finished }
        for job in try store.queue() { try await engine.cancel(job.id) }
    }

    @Test(
        "A quick job that takes much longer than it said stops at a frame when the share is used up, unless it may not pause",
        arguments: [(false, true), (true, true), (true, false)])
    func quickJobOverruns(isOlder: Bool, mayPause: Bool) async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let long = PretendJob("long", frames: 9, isHeld: true, counter: counter)
        let one = PretendJob("one", frames: 5, isHeld: true, counter: counter)
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        let engine = try Engine(store: store, mac: mac, clock: clock) { job in
            job.request.name == "long" ? long : one
        }
        let wish = try request("one") {
            ($0.expectedSeconds, $0.frames) = (60, try? FrameSet(parsing: "1-5"))
            $0.allowPauses = mayPause
        }
        var older: JobID?
        if isOlder {
            older = try await engine.add(wish, placement: .byHand(.hold)).id
            time.withLock { $0 += 1 }
        }
        let host = try await engine.add(try request("long"))
        await long.frameBegins()
        let newer: JobID
        if let older {
            newer = older
            try await engine.place(older, .automatic)
        } else {
            newer = try await engine.add(wish).id
        }
        let guest = try #require(try store.job(newer))
        await long.finishFrame()
        await one.frameBegins()
        time.withLock { $0 += 5 * 60 }
        await one.finishFrame()
        await one.frameBegins()
        time.withLock { $0 += 6 * 60 }
        await one.finishFrame()
        guard mayPause else {
            await one.frameBegins()
            for id in [host.id, guest.id] { try await engine.cancel(id) }
            return
        }
        await long.frameBegins()
        // The render keeps its place from here on.
        for _ in 0..<3 { await engine.decide() }
        #expect(await engine.state(of: try #require(try store.job(host.id))).state == .rendering)
        #expect(await engine.state(of: try #require(try store.job(guest.id))).state == .pausedForJob)
        #expect(counter.most == 1)
        for id in [host.id, guest.id] { try await engine.cancel(id) }
    }

    @Test(
        "Loading a render again after a break counts toward the share, and so does a break before a restart")
    func shareIsKept() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        let long = PretendJob("long", frames: 99, isHeld: true, counter: counter)
        let engine = try Engine(store: store, mac: mac, clock: clock) { [counter] job in
            job.request.name == "long"
                ? long : PretendJob(job.request.name, frames: 1, isHeld: false, counter: counter)
        }
        let host = try await engine.add(try request("long"))
        await long.frameBegins()
        // The next break closes its program, and loading it again takes 4 minutes.
        await long.closesWhenPaused { time.withLock { $0 += 4 * 60 } }
        let first = try await engine.add(try request("one") { $0.expectedSeconds = 60 })
        await long.finishFrame()
        try await waitUntil("it went in") { try state(first.id) == .finished }
        await long.frameBegins()
        let breaks = try #require(try store.job(host.id)?.findings.quickBreaks)
        let lost = breaks.reduce(0) { $0 + $1.upperBound.timeIntervalSince($1.lowerBound) }
        #expect(lost == 240)

        // A service that goes away during a break leaves it on record.
        let now = clock()
        try store.change(host.id) { $0.findings.breakSince = now }
        time.withLock { $0 += 5 * 60 }
        let next = try Engine(store: store, mac: mac, clock: clock) { [counter] job in
            PretendJob(job.request.name, frames: 9, isHeld: true, counter: counter)
        }
        await next.decide()
        #expect(try store.job(host.id)?.findings.quickBreaks?.count == breaks.count + 1)
        #expect(try store.job(host.id)?.findings.breakSince == nil)
        for service in [engine, next] { try await service.cancel(host.id) }
    }

    @Test("A break ends when somebody pauses the render during it, and counts until then")
    func pausedDuringABreak() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let long = PretendJob("long", frames: 9, isHeld: true, counter: counter)
        let one = quick("one")
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        let engine = try Engine(store: store, mac: mac, clock: clock) { job in
            job.request.name == "long" ? long : one
        }
        let host = try await engine.add(try request("long"))
        await long.frameBegins()
        let guest = try await engine.add(try request("one") { $0.expectedSeconds = 60 })
        await long.finishFrame()
        await one.frameBegins()
        time.withLock { $0 += 120 }
        try await engine.pause(host.id)
        let findings = try #require(try store.job(host.id)?.findings)
        #expect(findings.breakSince == nil)
        #expect(findings.quickBreaks?.map { $0.upperBound.timeIntervalSince($0.lowerBound) } == [120])
        await one.finishFrame()
        for id in [host.id, guest.id] where try store.job(id)?.state.hasEnded == false {
            try await engine.cancel(id)
        }
    }

    @Test("The first in line keeps its waiting time over a restart and an update")
    func frontIsKept() async throws {
        defer { remove() }
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        let start = clock()
        mac.state.withLock { $0.free = 20 << 30 }
        func make() throws -> Engine {
            try Engine(store: store, mac: mac, clock: clock) { [counter] job in
                PretendJob(job.request.name, frames: 9, isHeld: true, counter: counter)
            }
        }
        let engine = try make()
        let running = try await engine.add(try request("running") { $0.workload = .cpu })
        let big = try await engine.add(
            try request("big") { ($0.workload, $0.memoryBytes) = (.cpu, 60 << 30) })
        #expect(try store.job(big.id)?.findings.frontSince == start)
        time.withLock { $0 += 60 }
        _ = await engine.prepareUpdate()
        await engine.endUpdate()
        #expect(try store.job(big.id)?.findings.frontSince == start)
        time.withLock { $0 += 20 * 60 }
        let next = try make()
        await next.decide()
        #expect(try store.job(big.id)?.findings.frontSince == start)
        for service in [engine, next] {
            for id in [running.id, big.id] { try await service.cancel(id) }
        }
    }

    private func quick(_ name: String) -> PretendJob {
        PretendJob(name, frames: 1, isHeld: true, counter: counter)
    }

    @Test("A trial frame that takes longer than a quick job is stopped, and the job waits its turn")
    func trialRunsLong() async throws {
        defer { remove() }
        let long = slow("long")
        let unknown = slow("unknown")
        await unknown.closing.open()
        let engine = try engine(["long": long, "unknown": unknown])
        var settings = Settings()
        settings.limits.quickJob = 0.2
        await engine.set(settings)
        _ = try await engine.add(try request("long"))
        try await waitUntil("it renders") { await long.frame.reached == 1 }
        let job = try await engine.add(try request("unknown") { $0.expectedSeconds = nil })
        await long.frame.open()
        try await waitUntil("the trial is stopped") { await unknown.isInterrupted }
        await unknown.frame.open()
        try await waitUntil("it is back in line") { try state(job.id) == .waiting }
        #expect(try store.job(job.id)?.findings.frameTakesMoreThan == 0.2)
        try await engine.cancel(job.id)
        await finish(long)
    }
}
