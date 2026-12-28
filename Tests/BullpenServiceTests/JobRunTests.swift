import BullpenCore
import BullpenPrograms
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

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
    private var plan: [Int: [Behavior]] = [:]
    private var openings: [FrameFailure] = []
    private let scene: SceneFacts
    private var afterFrame: (@Sendable (Int) async -> Void)?

    init(frames: String = "1-3", folder: String? = nil, files: [String] = []) {
        var facts = SceneFacts(files: files)
        facts.frames = try! FrameSet(parsing: frames)
        facts.folder = folder
        scene = facts
    }

    /// What happens each time this frame is tried. Afterwards it works.
    func on(_ frame: Int, _ behaviors: Behavior...) { plan[frame] = behaviors }
    func always(_ frame: Int, _ behavior: Behavior) { plan[frame] = Array(repeating: behavior, count: 50) }
    func onOpening(_ failures: FrameFailure...) { openings = failures }
    func afterEachFrame(_ work: @escaping @Sendable (Int) async -> Void) { afterFrame = work }

    func open() async throws -> SceneFacts {
        opened += 1
        if !openings.isEmpty { throw openings.removeFirst() }
        isOpen = true
        return scene
    }

    func render(_ frame: Int, into folder: String, progress: @escaping @Sendable (Int, Int) -> Void)
        async throws -> [String]
    {
        #expect(isOpen, "asked for a frame while no program was open")
        rendered.append(frame)
        progress(1, 2)
        let behavior = plan[frame].flatMap { $0.isEmpty ? nil : $0[0] } ?? .save(tinyPNG)
        if plan[frame]?.isEmpty == false { plan[frame]!.removeFirst() }
        switch behavior {
        case .save(let data):
            try data.write(to: URL(filePath: folder).appending(path: "\(frame).png"))
            await afterFrame?(frame)
            return ["\(frame).png"]
        case .saveNothing: return []
        case .fail(let message): throw FrameFailure.failed(message)
        case .crash:
            isOpen = false
            throw FrameFailure.ended(.signaled(SIGSEGV))
        }
    }

    func close() { isOpen = false }
    func abort() { isOpen = false }
}

@Suite("Running one job", .timeLimit(.minutes(1)))
struct JobRunTests {
    private let home: URL
    private let output: URL
    private let store: Store

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        output = home.appending(path: "frames")
        store = try Store(folder: home.appending(path: "service"))
    }

    private func remove() { try? FileManager.default.removeItem(at: home) }

    private func add(_ change: (inout JobRecord.Request) throws -> Void = { _ in }) throws -> JobID {
        var request = JobRecord.Request(
            name: "Opening shot", command: ["render"], directory: "/", environment: [:],
            sender: Sender(name: "Script"), folder: output.path, workload: .gpu, waitsFor: [],
            allowPauses: true)
        try change(&request)
        return try store.add(request, at: Date()).id
    }

    private func run(_ job: JobID, _ worker: PretendWorker, pauseAfter: Int = .max) async -> JobRun.Outcome {
        await makeRun(job, worker).run { await worker.rendered.count >= pauseAfter }
    }

    private func makeRun(_ job: JobID, _ worker: PretendWorker) -> JobRun {
        var rules = JobRun.Rules()
        rules.pauseBeforeRetry = .zero
        return JobRun(job, store: store, worker: worker, rules: rules)
    }

    private var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? [])
            .filter { !$0.hasPrefix(".") }.sorted()
    }

    @Test("Every frame ends up in the output folder, and on record")
    func finishes() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        #expect(await run(job, worker) == .finished)
        #expect(files == ["1.png", "2.png", "3.png"])
        #expect(try store.frames(of: job).map(\.state) == [.done, .done, .done])
        #expect(await !worker.isOpen)
    }

    @Test("It uses the folder the scene names when the sender named none, and says so when nobody did")
    func folder() async throws {
        defer { remove() }
        let job = try add { $0.folder = nil }
        #expect(await run(job, PretendWorker(folder: output.path)) == .finished)
        #expect(files.count == 3)
        let lost = try add { $0.folder = nil }
        guard case .failed(let reason) = await run(lost, PretendWorker()) else { return #expect(Bool(false)) }
        #expect(reason.contains("output folder"))
    }

    @Test("A pause keeps the program open, and going on renders only what is missing")
    func pauseAndResume() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        let jobRun = makeRun(job, worker)
        #expect(await jobRun.run { await worker.rendered.count >= 2 } == .paused)
        #expect(await worker.isOpen)
        #expect(await jobRun.run { false } == .finished)
        #expect(await worker.rendered == [1, 2, 3])
        #expect(await worker.opened == 1)
    }

    @Test("After the service restarts, finished frames aren't rendered again")
    func restart() async throws {
        defer { remove() }
        let job = try add()
        _ = await run(job, PretendWorker(), pauseAfter: 2)
        let later = PretendWorker()
        #expect(await run(job, later) == .finished)
        #expect(await later.rendered == [3])
    }

    @Test("A finished frame whose file is gone is rendered again")
    func missingFile() async throws {
        defer { remove() }
        let job = try add()
        _ = await run(job, PretendWorker(), pauseAfter: 2)
        try FileManager.default.removeItem(at: output.appending(path: "1.png"))
        let later = PretendWorker()
        #expect(await run(job, later) == .finished)
        #expect(await later.rendered == [1, 3])
    }

    @Test("A crash between moving a frame and recording it loses nothing")
    func crashBeforeRecording() async throws {
        defer { remove() }
        let job = try add()
        _ = await run(job, PretendWorker(), pauseAfter: 1)
        // This is what the record and the folder look like after such a crash.
        try tinyPNG.write(to: output.appending(path: "2.png"))
        try store.record(
            FrameRecord(job: job, frame: 2, state: .placing, files: ["2.png"], attempts: 1, at: Date()))
        let later = PretendWorker()
        #expect(await run(job, later) == .finished)
        #expect(await later.rendered == [3])
        #expect(try store.frames(of: job).allSatisfy { $0.state == .done })
    }

    @Test("A cut-short file from such a crash isn't taken for a frame")
    func cutShortAfterCrash() async throws {
        defer { remove() }
        let job = try add()
        _ = await run(job, PretendWorker(), pauseAfter: 1)
        try tinyPNG.dropLast(9).write(to: output.appending(path: "2.png"))
        try store.record(
            FrameRecord(job: job, frame: 2, state: .placing, files: ["2.png"], attempts: 1, at: Date()))
        let later = PretendWorker()
        // The broken file is in the way. It may be someone's, so it isn't overwritten.
        guard case .inTheWay(let reason) = await run(job, later) else { return #expect(Bool(false)) }
        #expect(reason.contains("2.png"))
        #expect(try Data(contentsOf: output.appending(path: "2.png")) == tinyPNG.dropLast(9))
    }

    @Test("A file that was there before is never overwritten")
    func existingFile() async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: output.appending(path: "2.png"))
        let job = try add()
        guard case .inTheWay(let reason) = await run(job, PretendWorker()) else {
            return #expect(Bool(false))
        }
        #expect(reason.contains("2.png already exists"))
        #expect(try Data(contentsOf: output.appending(path: "2.png")) == Data("mine".utf8))
        #expect(try store.frames(of: job).map(\.frame) == [1])
    }

    @Test("A frame is tried again after a crash, an error, a cut-short file or no file at all")
    func retries() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        await worker.on(1, .crash, .fail("Out of memory"))
        await worker.on(2, .save(tinyPNG.dropLast(5)), .saveNothing, .crash)
        #expect(await run(job, worker) == .finished)
        #expect(await worker.rendered == [1, 1, 1, 2, 2, 2, 2, 3])
        #expect(await worker.opened == 3)
        #expect(try store.frames(of: job).map(\.attempts) == [3, 4, 1])
        #expect(files == ["1.png", "2.png", "3.png"])
    }

    @Test("A frame that never works is set aside, and the rest finishes")
    func setAside() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        await worker.always(2, .crash)
        #expect(await run(job, worker) == .failed("Frame 2 failed on every retry. The rest is finished"))
        #expect(await worker.rendered.filter { $0 == 2 }.count == 4)
        #expect(files == ["1.png", "3.png"])
    }

    @Test("When nothing works, it stops instead of trying every frame")
    func hopeless() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker(frames: "1-100")
        for frame in 1...100 { await worker.always(frame, .fail("No such texture")) }
        guard case .failed(let reason) = await run(job, worker) else { return #expect(Bool(false)) }
        #expect(reason.contains("last 3 frames"))
        #expect(await worker.rendered.count == 12)
    }

    @Test("Test frames wait for approval, and the rest never starts before it")
    func approval() async throws {
        defer { remove() }
        let job = try add { $0.testFrames = try FrameSet(parsing: "2") }
        let worker = PretendWorker()
        #expect(await run(job, worker) == .needsApproval)
        #expect(await run(job, worker) == .needsApproval)
        #expect(await worker.rendered == [2])
        #expect(await !worker.isOpen)
        try store.change(job) { $0.isApproved = true }
        #expect(await run(job, worker) == .finished)
        #expect(await worker.rendered == [2, 1, 3])
    }

    @Test("A program that can't open the scene is tried again, and one that never can isn't")
    func opening() async throws {
        defer { remove() }
        let worker = PretendWorker()
        await worker.onOpening(.ended(.exited(1)), .ended(.signaled(SIGABRT)))
        #expect(await run(try add { $0.folder = output.appending(path: "a").path }, worker) == .finished)
        #expect(await worker.opened == 3)
        let refusing = PretendWorker()
        await refusing.onOpening(.impossible("This scene saves a movie file"))
        #expect(await run(try add(), refusing) == .failed("This scene saves a movie file"))
        #expect(await refusing.opened == 1)
    }

    @Test("Each frame records the version of the scene that was loaded, not the newest one on disk")
    func sceneVersions() async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let scene = home.appending(path: "shot.blend")
        try Data("one".utf8).write(to: scene)
        let job = try add()
        let worker = PretendWorker(files: [scene.path])
        await worker.afterEachFrame { frame in
            // Someone saves the scene while frame 1 renders. The open program still has the old one.
            if frame == 1 { try? Data("two, longer".utf8).write(to: scene) }
        }
        await worker.on(3, .crash)
        #expect(await run(job, worker) == .finished)
        let versions = try store.frames(of: job).map(\.scene)
        #expect(versions[0] != nil)
        #expect(versions[0] == versions[1])
        // The crash made the program load the scene again.
        #expect(versions[2] != versions[1])
    }
}
