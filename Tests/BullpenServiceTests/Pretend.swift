import BullpenCore
import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Foundation
import Synchronization
import Testing

@testable import BullpenService

/// A Mac that is whatever a test says it is.
final class PretendMac: MacReader {
    struct State {
        var free: Int64 = 100 << 30
        var outside: [String] = []
        var hold: MacHold?
        var stillRunning: Set<ProcessIdentity> = []
        /// What each program takes, once it is asked for.
        var memory: Int64 = 1 << 20
        var freeDisk: Int64?
        var power: PowerState?
        var idle: Double?
        var resets: [Date] = []
        var isHot = false
        var isShortOfMemory = false
        /// Holds back what was read until a test opens it.
        var slow: Gate?
    }
    let state = Shared(State())

    func read(ours: Set<ProcessIdentity>, leftOver: Set<ProcessIdentity>) async -> MacReading? {
        let slow = state.withLock { $0.slow }
        var reading = state.withLock { state in
            MacReading(
                totalMemory: 128 << 30, freeMemory: state.free, outsideGPUJobs: state.outside,
                hold: state.hold,
                memory: Dictionary(
                    uniqueKeysWithValues: ours.union(leftOver.intersection(state.stillRunning)).map {
                        ($0, state.memory)
                    }),
                stillRunning: state.stillRunning.intersection(leftOver),
                power: state.power, idleSeconds: state.idle, gpuResets: state.resets)
        }
        (reading.isHot, reading.isShortOfMemory) = state.withLock { ($0.isHot, $0.isShortOfMemory) }
        await slow?.wait()
        return reading
    }
    func freeSpace(at folder: String) -> Int64? { state.withLock { $0.freeDisk } }
}

/// Counts how many jobs render at the same time.
final class Counter: Sendable {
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
actor PretendJob: Performance {
    let name: String
    let counter: Counter
    private var left: Int
    private let isHeld: Bool
    private var gate: CheckedContinuation<Void, Never>?
    private var isInterrupted = false
    private(set) var closed = 0
    private(set) var isOpen = false
    private var whileLoading: (@Sendable () -> Void)?
    var isLoaded: Bool { isOpen }
    /// What it says about the frame it renders, if a test wants it to say something.
    let frame = Shared<JobRun.Current?>(nil)
    nonisolated var current: JobRun.Current? { frame.withLock { $0 } }

    init(_ name: String, frames: Int, isHeld: Bool, counter: Counter) {
        self.name = name
        left = frames
        self.isHeld = isHeld
        self.counter = counter
    }

    func run(
        willRun: @escaping ChildProcess.WillRun, shouldPause: @escaping @Sendable () async -> Bool
    ) async -> JobRun.Outcome {
        counter.begin(name)
        defer { counter.end() }
        if !isOpen { whileLoading?() }
        isOpen = true
        while left > 0 {
            if await shouldPause() {
                if whileLoading != nil { isOpen = false }
                return .paused
            }
            if isHeld { await withCheckedContinuation { gate = $0 } } else { await Task.yield() }
            if isInterrupted { return .interrupted }
            left -= 1
        }
        return .finished
    }

    /// From the next pause on, its program doesn't stay open, and this happens while it loads again.
    func closesWhenPaused(_ whileLoading: @escaping @Sendable () -> Void) { self.whileLoading = whileLoading }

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
    func interrupt() {
        isInterrupted = true
        gate?.resume()
        gate = nil
    }
}

/// A value that a test and the code it tests both change.
final class Shared<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
    func withLock<Result: Sendable>(_ work: (inout Value) -> Result) -> Result {
        value.withLock { work(&$0) }
    }
}

/// A door that stays shut until a test opens it.
actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// How often somebody came to it.
    private(set) var reached = 0

    func wait() async {
        reached += 1
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
        isOpen = true
        for one in waiting { one.resume() }
        waiting = []
    }
}

struct NeverHappened: Error { let what: String }

func waitUntil(_ what: String, _ condition: () async throws -> Bool) async throws {
    for _ in 0..<15_000 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    throw NeverHappened(what: what)
}

/// Long enough for anything wrong to happen.
func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }

extension ImageAsk {
    /// - Parameter copy: Without one, it is a whole PNG image.
    static func pretend(
        _ job: JobID, file: String = "/projects/one/look.png", copy: Data = tinyPNG,
        from sender: Sender = Sender(name: "Script", project: "/projects/one"), at: Date = Date()
    ) -> ImageAsk {
        ImageAsk(
            job: job, file: file, width: 3840, height: 2160, bytes: 9_000_000,
            modifiedAt: Date(timeIntervalSince1970: 1_800_000_000), at: at, copyData: copy, sender: sender)
    }
}

/// The smallest valid PNG: one gray pixel.
let tinyPNG = Data(
    base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNoAAAAggCBd81ytgAAAABJRU5ErkJggg==")!

/// A render program that does what a test tells it to.
actor PretendWorker: FrameWorker {
    enum Behavior: Sendable {
        case save(Data)
        case fail(String)
        case crash, saveNothing
    }

    let program: ChildProcess? = nil
    private(set) var rendered: [Int] = []
    private(set) var opened = 0
    private(set) var isOpen = false
    private var isInterrupted = false
    private var plan: [Int: [Behavior]] = [:]
    private var openings: [FrameFailure] = []
    private let scene: SceneFacts
    private var afterFrame: (@Sendable (Int) async -> Void)?

    init(
        frames: String = "1-3", folder: String? = nil, files: [String] = [], facts: SceneFacts? = nil
    ) {
        var facts = facts ?? SceneFacts(files: files)
        facts.frames = try! FrameSet(parsing: frames)
        facts.folder = folder
        scene = facts
    }

    /// What happens each time this frame is tried. Afterwards it works.
    func on(_ frame: Int, _ behaviors: Behavior...) { plan[frame] = behaviors }
    func always(_ frame: Int, _ behavior: Behavior) { plan[frame] = Array(repeating: behavior, count: 50) }
    func onOpening(_ failures: FrameFailure...) { openings = failures }
    func afterEachFrame(_ work: @escaping @Sendable (Int) async -> Void) { afterFrame = work }

    func open(willRun: @escaping ChildProcess.WillRun) async throws -> SceneFacts {
        if isInterrupted { throw FrameFailure.interrupted }
        opened += 1
        if !openings.isEmpty { throw openings.removeFirst() }
        isOpen = true
        return scene
    }

    func render(_ frame: Int, into folder: String, progress: @escaping @Sendable (Int, Int) -> Void)
        async throws
    {
        if isInterrupted { throw FrameFailure.interrupted }
        #expect(isOpen, "asked for a frame while no program was open")
        rendered.append(frame)
        progress(1, 2)
        let behavior = plan[frame].flatMap { $0.isEmpty ? nil : $0[0] } ?? .save(tinyPNG)
        if plan[frame]?.isEmpty == false { plan[frame]!.removeFirst() }
        switch behavior {
        case .save(let data):
            try data.write(to: URL(filePath: folder).appending(path: "\(frame).png"))
            await afterFrame?(frame)
        case .saveNothing: break
        case .fail(let message): throw FrameFailure.failed(message)
        case .crash:
            isOpen = false
            throw FrameFailure.ended(.signaled(SIGSEGV))
        }
    }

    func close() { isOpen = false }
    func interrupt() {
        isInterrupted = true
        isOpen = false
    }
}
