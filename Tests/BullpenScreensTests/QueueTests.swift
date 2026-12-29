import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenScreens

@Suite("What the app knows about the queue") @MainActor
struct QueueTests {
    @Test("It shows what renders, then what comes next, and keeps to the job somebody picked")
    func current() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        #expect(queue.connection == .connected && queue.current == JobID(12))
        #expect(queue.next?.job == JobID(13))
        #expect(queue.waiting.map(\.job) == [14, 15].map { JobID($0) }, "one that needs approval isn't next")
        #expect(queue.senders.map(\.name) == ["Claude Code", "Codex"])

        queue.pick(JobID(15))
        await queue.look()
        #expect(queue.shown?.job == JobID(15))
        // Picking the one that renders means going along with whatever renders.
        queue.pick(JobID(12))
        #expect(queue.picked == nil)
        queue.pick(JobID(15))
        // Nobody knows the job any more, and then the app follows the render again.
        service.state.withLock { $0.status.line.removeAll { $0.job == JobID(15) } }
        await queue.look()
        await queue.look()
        #expect(queue.shown?.job == JobID(12))
        service.state.withLock { $0.status.rendering = [] }
        await queue.look()
        #expect(queue.current == JobID(13))
    }

    @Test("All frame times are asked for only when there are new ones")
    func frameTimes() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        func timesAsked() -> Int { service.state.withLock { $0.asked.count { $0 == "every frame" } } }
        for _ in 0..<3 { await queue.look() }
        #expect(queue.frameTimes.count == 96 && timesAsked() == 1)
        service.state.withLock { $0.status.rendering[0].framesDone = 97 }
        for _ in 0..<2 { await queue.look() }
        #expect(timesAsked() == 2)
        // Rendered again, so there are as many as before.
        service.state.withLock { $0.status.rendering[0].latestFrame?.at += 60 }
        for _ in 0..<2 { await queue.look() }
        #expect(timesAsked() == 3)
        // One from an issue that is in no list any more.
        service.state.withLock {
            $0.older = [pretendJob(3, "Old shot", .failed) { ($0.framesDone, $0.framesTotal) = (5, 9) }]
        }
        queue.open(JobID(3))
        #expect(queue.current == JobID(3))
        for _ in 0..<4 { await queue.look() }
        #expect(queue.shown?.name == "Old shot" && timesAsked() == 4)
    }

    @Test("Programs and history are asked for only by the screen that shows them")
    func onlyWhatIsShown() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        #expect(queue.mac?.programs == nil && queue.issues == nil)
        queue.screen = .mac
        await queue.look()
        #expect(queue.mac?.programs?.count == 3 && queue.issues?.issues.count == 3)
    }

    @Test("When the service goes away nothing old stays on screen, and it comes back by itself")
    func unreachable() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        service.state.withLock { $0.unreachable = .notRunning }
        await queue.look()
        #expect(
            queue.connection == .notRunning && queue.status == nil && queue.shown == nil && queue.mac == nil)
        service.state.withLock { $0.unreachable = .notAllowed }
        await queue.look()
        #expect(queue.connection == .refused("This app isn't allowed to reach the Bullpen service."))
        service.state.withLock { $0.unreachable = nil }
        await queue.look()
        #expect(queue.connection == .connected && queue.shown?.job == JobID(12))
    }

    @Test("Moving a job up or down puts it behind the right one")
    func move() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        await queue.move(JobID(15), by: -1)
        // Job 14 stands between them and needs approval. Behind it, a job would wait for as long as that takes.
        await queue.move(JobID(13), by: 1)
        await queue.move(JobID(14), by: -1)
        // At the ends there is nowhere to go.
        await queue.move(JobID(13), by: -1)
        await queue.move(JobID(15), by: 1)
        #expect(service.state.withLock { $0.changes } == ["15 next", "13 after:15"])
    }

    @Test("A refusal says why, until something works")
    func refusal() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        await queue.look()
        let why = "Export can't pause, because it runs as one piece. It can be cancelled"
        service.state.withLock { $0.refusal = Problem(.notPossibleNow, why) }
        await queue.control(JobID(12), .pause)
        #expect(queue.problem == why)
        service.state.withLock { $0.refusal = nil }
        await queue.control(JobID(12), .pause)
        #expect(queue.problem == nil && service.state.withLock { $0.changes } == ["pause 12"])
    }

    @Test("However often somebody clicks, it asks at the same pace afterwards")
    func pace() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        let window = Task { await queue.follow() }
        while queue.connection != .connected { try await Task.sleep(for: .milliseconds(10)) }
        for id in [13, 14, 15, 12, 13, 14, 15, 13] {
            queue.pick(JobID(id))
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(queue.shown?.job == JobID(13), "a click shows the job right away")
        func looks() -> Int { service.state.withLock { $0.asked.count { $0 == StatusAsk.name } } }
        let before = looks()
        try await Task.sleep(for: .milliseconds(2500))
        #expect(looks() - before <= 4)
        window.cancel()
        await window.value
    }

    @Test("It follows the queue until its window is gone")
    func follow() async throws {
        let service = try busyQueue()
        let queue = Queue(service)
        let window = Task { await queue.follow() }
        while queue.connection != .connected { await Task.yield() }
        window.cancel()
        await window.value
    }
}

@Suite("The timing chart")
struct TimingTests {
    private func times(_ seconds: [Int: Double]) -> [JobReport.Details.FrameTime] {
        seconds.map { .init(frame: $0, seconds: $1) }
    }

    @Test(
        "Each frame has a bar in its own place, whatever the order they finished in, and slow ones stand out")
    func bars() {
        let timing = Timing(
            frames: FrameSet(1...12), times: times([1: 10, 2: 11, 5: 10, 9: 40, 12: 9]), rendering: 6, done: 5
        )
        #expect(timing.bars.map(\.seconds) == [10, 11, nil, nil, 10, nil, nil, nil, 40, nil, nil, 9])
        #expect(timing.bars.indices.filter { timing.bars[$0].isSlow } == [8])
        #expect(timing.words(for: 8) == "Frame 9: 40 s to render")
        #expect(timing.words(for: 2) == "Frame 3: no render time")
        #expect(timing.words(for: 12) == nil)
    }

    @Test("A long job shares its bars, and says so")
    func longJob() {
        let timing = Timing(
            frames: FrameSet(1...2400), times: (1...10).map { .init(frame: $0, seconds: Double($0)) },
            rendering: 11, done: 10)
        #expect(timing.bars.count == Timing.mostBars)
        #expect(timing.words(for: 0) == "Frames 1 to 10: 5.5 s per frame")
    }

    @Test("Nine innings cover every frame once, and a job with fewer frames has none")
    func innings() {
        let timing = Timing(
            frames: FrameSet(1...20), times: (1...4).map { .init(frame: $0, seconds: 10) }, rendering: 5,
            done: 4)
        #expect(timing.innings == [10, 10] + Array(repeating: nil, count: 7))
        #expect(timing.inning == 2)
        #expect(Timing(frames: FrameSet(1...8), times: [], rendering: 1, done: 0).innings.isEmpty)
        #expect(Timing(frames: nil, times: [], rendering: nil, done: nil).bars.isEmpty)
    }

    @Test("A gap between readings is no line")
    func gaps() {
        let now = Date()
        func at(_ ago: Double, _ value: Double?) -> (at: Date, value: Double?) {
            (now.addingTimeInterval(-ago), value)
        }
        let found = Curve.stretches(
            [at(400, 5), at(300, 0), at(290, 50), at(200, 100), at(190, nil), at(180, 100), at(0, 200)],
            most: 100,
            now: now)
        #expect(found.map(\.count) == [2, 2, 1])
        #expect(found[0][0].x == 0 && found[2][0] == CGPoint(x: 1, y: 1))
    }
}
