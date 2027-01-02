import BullpenCore
import BullpenMac
import BullpenProtocol
import Foundation
import Synchronization
import Testing

@testable import BullpenPrograms
@testable import BullpenService

@Suite("Waiting for something that may never come", .timeLimit(.minutes(1)))
struct WaitingTests {
    private let folder = URL(filePath: "/pretend-\(UUID().uuidString)")

    @Test("A pause that was cut short before it began doesn't begin")
    func rest() async {
        var rest = Rest()
        rest.cutShort()
        await rest.begin(.seconds(600)).value
    }

    @Test("Work comes back with its result or its error")
    func answers() async throws {
        struct Broken: Error {}
        let work = DriveWork()
        let wait = DriveWork.Wait()
        let seven = await work.run(in: folder, patience: .seconds(600), wait: wait) { 7 }
        #expect(try seven?.get() == 7)
        let broken = await work.run(in: folder, patience: .seconds(600), wait: wait) { throw Broken() }
        #expect(throws: Broken.self) { try broken?.get() }
    }

    @Test("Waiting that was cut short before it began ends at once")
    func cutShortBefore() async {
        let wait = DriveWork.Wait()
        wait.cutShort()
        let answer = await DriveWork().run(in: folder, patience: .seconds(600), wait: wait) {
            Thread.sleep(forTimeInterval: 1)
        }
        #expect(answer == nil)
    }

    @Test(
        "Work that nobody waits for any more doesn't begin, and later work comes after what is still going on"
    )
    func givenUp() async throws {
        let work = DriveWork()
        let isBack = DispatchSemaphore(value: 0)
        let done = Shared([String]())
        let first = await work.run(in: folder, patience: .milliseconds(50), wait: .init()) {
            isBack.wait()
            done.withLock { $0.append("first") }
        }
        let second = await work.run(in: folder, patience: .milliseconds(50), wait: .init()) {
            done.withLock { $0.append("second") }
        }
        #expect(first == nil && second == nil)
        // Another folder isn't held up.
        let other = await work.run(in: URL(filePath: "/other"), patience: .seconds(600), wait: .init()) {
            true
        }
        #expect(try other?.get() == true)
        isBack.signal()
        let third = await work.run(in: folder, patience: .seconds(600), wait: .init()) {
            done.withLock { $0.append("third") }
        }
        #expect(third != nil)
        #expect(done.withLock { $0 } == ["first", "third"])
    }

    @Test("Nothing happens after someone gave up, and nobody can give up once it happens")
    func commit() async throws {
        let work = DriveWork()
        let mayGoOn = DispatchSemaphore(value: 0)
        let didIt = Shared(false)
        let tooLate = await work.run(in: "place", patience: .milliseconds(50), wait: .init()) { commit in
            mayGoOn.wait()
            try commit()
            didIt.withLock { $0 = true }
        }
        #expect(tooLate == nil)
        mayGoOn.signal()
        let committed = await work.run(in: "place", patience: .milliseconds(50), wait: .init()) { commit in
            try commit()
            Thread.sleep(forTimeInterval: 0.8)
            return 7
        }
        #expect(try committed?.get() == 7)
        #expect(!didIt.withLock { $0 })
    }
}

@Suite("Starting programs whose log doesn't open", .timeLimit(.minutes(1)))
struct StuckStartTests {
    private let folder: URL
    private let log: String

    /// Opening a pipe that nobody reads waits without end, like a file on a drive that doesn't answer.
    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        log = folder.appending(path: "render.log").path
        try #require(mkfifo(log, 0o600) == 0)
    }
    /// Lets the call that is stuck end, so that no thread is left behind.
    private func release() {
        close(open(log, O_RDONLY | O_NONBLOCK))
        try? FileManager.default.removeItem(at: folder)
    }
    private func setup(_ command: [String], patience: Duration) -> ChildProcess.Setup {
        var setup = ChildProcess.Setup(
            command: command, directory: folder.path, environment: ["PATH": "/bin:/usr/bin"], log: log)
        setup.patience = patience
        return setup
    }

    @Test("A program that couldn't start in time never runs, also when its log opens later")
    func neverRuns() async throws {
        defer { release() }
        let mark = folder.appending(path: "ran").path
        let announced = Shared(false)
        await #expect(throws: ChildProcess.LaunchFailure.self) {
            _ = try await ChildProcess.launch(
                setup(["/usr/bin/touch", mark], patience: .milliseconds(100)), wait: .init()
            ) { _ in announced.withLock { $0 = true } }
        }
        let reader = open(log, O_RDONLY | O_NONBLOCK)
        try await Task.sleep(for: .milliseconds(300))
        close(reader)
        #expect(!FileManager.default.fileExists(atPath: mark))
        #expect(!announced.withLock { $0 })
    }

    @Test(
        "A job that can't start gives its place back after a while, and at once when it is cancelled",
        arguments: [true, false], ["whole", "frames"])
    func givesThePlaceBack(_ isCancelled: Bool, _ kind: String) async throws {
        defer { release() }
        let store = try Store(folder: folder.appending(path: "service"))
        let (folder, setup) = (folder, setup)
        let engine = try Engine(store: store, mac: PretendMac()) { job in
            var own = setup(["/usr/bin/true"], isCancelled ? .seconds(600) : .milliseconds(200))
            if job.request.name == "free" { own.log = folder.appending(path: "other.log").path }
            guard kind == "frames", job.request.name == "stuck" else { return CommandRun(own) }
            let worker = CommandWorker(
                ["/usr/bin/true", "{frame}", "{into}"], frames: FrameSet([1]), setup: own)
            return JobRun(job.id, store: store, worker: worker)
        }
        func request(_ name: String) -> JobRecord.Request {
            JobRecord.Request(
                name: name, command: ["/usr/bin/true"], directory: "/", environment: [:],
                sender: Sender(name: "Script"), folder: folder.appending(path: name).path,
                frameCommand: kind == "frames" ? ["true"] : nil, workload: .gpu, memoryBytes: 1 << 20,
                waitsFor: [],
                allowPauses: false)
        }
        let stuck = try await engine.add(request("stuck"))
        let free = try await engine.add(request("free"))
        try await settle()
        #expect(try store.job(free.id)?.state == .waiting || !isCancelled)
        if isCancelled { try await engine.cancel(stuck.id) }
        try await waitUntil("the other one finishes") { try store.job(free.id)?.state == .finished }
        if !isCancelled {
            let state = await engine.state(of: try #require(try store.job(stuck.id)))
            #expect(state.state == .paused)
            #expect(state.reason?.contains("allow access") == true)
            try await engine.cancel(stuck.id)
        }
        try await waitUntil("nothing is left") { await !engine.isBusy }
    }
}
