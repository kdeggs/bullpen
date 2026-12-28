import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import Synchronization
import Testing

@testable import BullpenService

/// A Mac that is whatever a test says it is.
private final class PretendMac: MacReader {
    struct State {
        var free: Int64 = 100 << 30
        var outside: [String] = []
        var hold: MacHold?
        var stillRunning: Set<ProcessIdentity> = []
    }
    let state = Shared(State())

    func read(ours groups: [pid_t], lookingFor programs: Set<ProcessIdentity>) async -> MacReading? {
        state.withLock {
            MacReading(
                totalMemory: 128 << 30, freeMemory: $0.free, outsideGPUJobs: $0.outside, hold: $0.hold,
                stillRunning: $0.stillRunning.intersection(programs))
        }
    }
}

/// Counts how many jobs render at the same time.
private final class Counter: Sendable {
    private let state = Mutex((now: 0, most: 0, order: [String]()))
    var most: Int { state.withLock { $0.most } }
    var order: [String] { state.withLock { $0.order } }

    func begin(_ name: String) {
        state.withLock {
            $0.now += 1
            $0.most = max($0.most, $0.now)
            $0.order.append(name)
        }
    }
    func end() { state.withLock { $0.now -= 1 } }
}

/// A job with a number of frames, each of which only ends when the test says so, or right away.
private actor PretendJob: Performance {
    let name: String
    let counter: Counter
    private var left: Int
    private let isHeld: Bool
    private var gate: CheckedContinuation<Void, Never>?
    private var isAborted = false
    private(set) var closed = 0
    private(set) var isOpen = false
    let group: pid_t? = nil
    let current: JobRun.Current? = nil

    init(_ name: String, frames: Int, isHeld: Bool, counter: Counter) {
        self.name = name
        left = frames
        self.isHeld = isHeld
        self.counter = counter
    }

    func run(shouldPause: @escaping @Sendable () async -> Bool) async -> JobRun.Outcome {
        counter.begin(name)
        defer { counter.end() }
        isOpen = true
        while left > 0 {
            if await shouldPause() { return .paused }
            if isHeld { await withCheckedContinuation { gate = $0 } } else { await Task.yield() }
            if isAborted { return .failed("Cancelled") }
            left -= 1
        }
        return .finished
    }

    /// Waits until a frame is rendering.
    func frameBegins() async {
        for _ in 0..<5000 where gate == nil && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(gate != nil, "\(name) isn't rendering a frame")
    }

    /// Ends the frame that is rendering, once it has begun.
    func finishFrame() async {
        await frameBegins()
        gate?.resume()
        gate = nil
    }
    func close() {
        closed += 1
        isOpen = false
    }
    func abort() {
        isAborted = true
        gate?.resume()
        gate = nil
    }
}

/// A value that a test and the code it tests both change.
private final class Shared<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
    func withLock<Result: Sendable>(_ work: (inout Value) -> Result) -> Result {
        value.withLock { work(&$0) }
    }
}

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
            name: name, command: ["blender"], directory: "/", environment: [:],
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

    private struct NeverHappened: Error { let what: String }

    private func waitUntil(_ what: String, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<5000 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw NeverHappened(what: what)
    }

    private func state(_ id: JobID, _ engine: Engine) async throws -> JobReport.State {
        await engine.state(of: try #require(try store.job(id))).state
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
            func read(ours: [pid_t], lookingFor: Set<ProcessIdentity>) async -> MacReading? { nil }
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

    @Test("Pause waits for the frame, closes the program, and resume goes on")
    func pause() async throws {
        defer { remove() }
        let engine = try engine(held: true)
        let job = try await engine.add(try request("shot"))
        let running = try await performance("shot")
        try await engine.pause(job.id)
        #expect(try await state(job.id, engine) == .rendering)
        await running.finishFrame()
        try await waitUntil("it paused") { try store.job(job.id)?.state == .paused }
        #expect(await running.closed == 1)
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
            var group: pid_t? { nil }
            var current: JobRun.Current? { nil }
            func run(shouldPause: @escaping @Sendable () async -> Bool) async -> JobRun.Outcome {
                isThere ? .finished : .blocked("The drive \"Renders\" isn't connected")
            }
            func close() {}
            func abort() {}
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

    @Test("Scripts take turns, one at a time")
    func turns() async throws {
        defer { remove() }
        let engine = try engine()
        func turn(_ name: String) throws -> JobRecord.Request {
            try request(name) {
                $0.isTurn = true
                $0.frames = nil
            }
        }
        let (first, script) = try await engine.turn(try turn("first"), group: nil)
        let second = Task { try await engine.turn(try turn("second"), group: nil) }
        try await waitUntil("the second is in line") { try store.queue().count == 2 }
        await engine.decide()
        #expect(try store.job(first)?.state == .rendering)
        #expect(try store.queue().last?.state == .waiting)
        await script.end(.finished)
        let (id, other) = try await second.value
        #expect(try store.job(id)?.state == .rendering)
        await other.end(.failed("The script ended with code 3"))
        try await waitUntil("both ended") { try store.queue().isEmpty }
        #expect(try store.job(id)?.reason == "The script ended with code 3")
    }

    @Test("A script can offer a pause between frames, and waits until it gets its place back")
    func checkpoint() async throws {
        defer { remove() }
        let engine = try engine(held: true)
        let (id, script) = try await engine.turn(
            try request("script") {
                $0.isTurn = true
                $0.frames = nil
            }, group: nil)
        // Nobody needs the place, so it goes straight on.
        await script.checkpoint()
        #expect(try await state(id, engine) == .rendering)
        _ = try await engine.add(try request("urgent", frames: "1"), placement: .first)
        let pausing = Task { await script.checkpoint() }
        let urgent = try await performance("urgent")
        #expect(try await state(id, engine) == .pausedForJob)
        await urgent.finishFrame()
        await pausing.value
        #expect(try await state(id, engine) == .rendering)
        await script.end(.finished)
        try await waitUntil("all ended") { try store.queue().isEmpty }
        #expect(counter.most == 1)
    }

    @Test("Cancelling a script that is still waiting lets it go")
    func cancelWaitingTurn() async throws {
        defer { remove() }
        mac.state.withLock { $0.hold = .queuePaused }
        let engine = try engine()
        let waiting = Task {
            try await engine.turn(try request("script") { $0.isTurn = true }, group: nil)
        }
        try await waitUntil("it is in line") { try store.queue().count == 1 }
        let id = try #require(try store.queue().first?.id)
        try await engine.cancel(id)
        _ = try await waiting.value
        #expect(try store.job(id)?.state == .cancelled)
    }
}
