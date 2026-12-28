import BullpenCore
import BullpenPrograms
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

/// The same numbers every time for the same seed.
private struct Dice: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A program that takes a random time for everything, and sometimes fails. Its finished frames outlive it.
private actor UnsteadyJob: Performance {
    private let counter: Counter
    private let done: Shared<Int>
    private let isApproved: @Sendable () -> Bool
    private var dice: Dice
    private var isInterrupted = false
    private(set) var isLoaded = false
    nonisolated var current: JobRun.Current? { nil }

    init(_ counter: Counter, done: Shared<Int>, seed: UInt64, isApproved: @escaping @Sendable () -> Bool) {
        self.counter = counter
        self.done = done
        self.isApproved = isApproved
        dice = Dice(state: seed)
    }

    private func nap() async {
        try? await Task.sleep(for: .microseconds(Int.random(in: 0..<1500, using: &dice)))
    }

    func run(
        willRun: @escaping ChildProcess.WillRun, shouldPause: @escaping @Sendable () async -> Bool
    ) async -> JobRun.Outcome {
        counter.begin("job")
        defer { counter.end() }
        while done.withLock({ $0 }) < 5 {
            if isInterrupted {
                await nap()
                return .interrupted
            }
            if done.withLock({ $0 }) == 1, !isApproved() { return .needsApproval }
            isLoaded = true
            await nap()
            if await shouldPause() { return .paused }
            await nap()
            if isInterrupted { continue }
            if Int.random(in: 0..<25, using: &dice) == 0 { return .failed("It was unlucky") }
            done.withLock { $0 += 1 }
        }
        return .finished
    }
    func close() async {
        await nap()
        isLoaded = false
    }
    func interrupt() { isInterrupted = true }
}

@Suite("Wishes in any order", .timeLimit(.minutes(5)))
struct AnyOrderTests {
    /// `BULLPEN_NIGHTS` asks for more of everything that is random.
    private static let seeds: ClosedRange<Int> = {
        let nights = ProcessInfo.processInfo.environment["BULLPEN_NIGHTS"].flatMap { Int($0) } ?? 0
        return 1...max(20, nights / 20)
    }()

    @Test(
        "Whatever people ask for and whenever, one job runs at a time, and every job can be brought to its end",
        arguments: seeds)
    func wishes(_ seed: Int) async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try Store(folder: home)
        let mac = PretendMac()
        let counter = Counter()
        let progress = Shared<[JobID: Shared<Int>]>([:])
        let next = Shared<UInt64>(UInt64(seed) * 1000)
        var settings = Settings()
        settings.limits.quickJob = 0.004
        let engine = try Engine(store: store, mac: mac, settings: settings) { job in
            let done = progress.withLock { all in
                let done = all[job.id] ?? Shared(0)
                all[job.id] = done
                return done
            }
            let number = next.withLock {
                $0 += 1
                return $0
            }
            if number % 3 == 0 { try? await Task.sleep(for: .microseconds(700)) }
            return UnsteadyJob(counter, done: done, seed: number) {
                (try? store.job(job.id)?.isApproved) ?? false
            }
        }

        var dice = Dice(state: UInt64(seed))
        func request(_ index: Int) throws -> JobRecord.Request {
            let expected = [nil, 0.002, 7200][index % 3]
            return JobRecord.Request(
                name: "\(index)", command: ["blender", "-b", "shot.blend", "-a"], directory: "/",
                environment: [:],
                sender: Sender(name: "Script"), frames: try FrameSet(parsing: "1-5"), workload: .gpu,
                memoryBytes: 1 << 30, expectedSeconds: expected, waitsFor: [], allowPauses: true)
        }
        var jobs: [JobID] = []
        for index in 0..<5 { jobs.append(try await engine.add(try request(index)).id) }
        var last = try request(5)
        last.waitsFor = [jobs[0]]
        jobs.append(try await engine.add(last).id)
        // Scripts that render in their own terminal, and ask between their frames.
        var scripts: [JobID] = []
        for index in 6..<8 {
            var script = try request(index)
            script.isTurn = true
            let (id, turn) = try await engine.turn(script, caller: nil)
            scripts.append(id)
            Task {
                var mayRun = await turn.itsTurn()
                for _ in 0..<4 where mayRun {
                    counter.begin("script")
                    try? await Task.sleep(for: .microseconds(900))
                    counter.end()
                    mayRun = try await engine.checkpoint(id) == true
                }
                await engine.endTurn(id, .finished)
            }
        }
        let looking = Task {
            while !Task.isCancelled {
                await engine.decide()
                try? await Task.sleep(for: .milliseconds(3))
            }
        }
        defer { looking.cancel() }

        var wishes: [JobID: String] = [:]
        for _ in 0..<200 {
            let id = (jobs + scripts).randomElement(using: &dice)!
            switch Int.random(in: 0..<9, using: &dice) {
            case 0, 1:
                // A script that hasn't offered a pause yet refuses.
                do {
                    try await engine.pause(id)
                    wishes[id] = "pause"
                } catch is Engine.Refusal {}
            case 2, 3, 4:
                try await engine.resume(id)
                wishes[id] = "resume"
            case 5:
                try await engine.cancel(id)
                wishes[id] = "cancel"
            case 6: try await engine.approve(id)
            case 7:
                let placement = [Placement.first, .automatic, .background].randomElement(using: &dice)!
                try await engine.place(id, placement)
            default: mac.state.withLock { $0.freeDisk = Bool.random(using: &dice) ? 1 : nil }
            }
            if Bool.random(using: &dice) {
                try await Task.sleep(for: .microseconds(Int.random(in: 0..<2500, using: &dice)))
            }
        }
        mac.state.withLock { $0.freeDisk = nil }
        // The last wish is the one that counts.
        try await settle()
        for (id, wish) in wishes {
            let state = try #require(try store.job(id)).state
            if wish == "cancel" { #expect(state.hasEnded, "seed \(seed), \(id): \(state)") }
            if wish == "pause" {
                #expect(state != .waiting && state != .rendering, "seed \(seed), \(id): \(state)")
            }
        }

        func bringToTheEnd() async throws -> Bool {
            for id in jobs {
                try await engine.approve(id)
                if try store.job(id)?.state != .finished { try await engine.resume(id) }
            }
            for id in scripts where try store.job(id)?.state == .paused { try await engine.resume(id) }
            try await Task.sleep(for: .milliseconds(20))
            let hasEnded = try scripts.allSatisfy { try store.job($0)?.state.hasEnded == true }
            return try hasEnded && jobs.allSatisfy { try store.job($0)?.state == .finished }
        }
        var isOver = false
        for _ in 0..<200 where !isOver { isOver = try await bringToTheEnd() }
        #expect(isOver, "seed \(seed)")
        try await waitUntil("nothing is left of seed \(seed)") { await !engine.isBusy }
        #expect(counter.most == 1, "seed \(seed)")
    }
}
