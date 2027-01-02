import BullpenCore
import BullpenFrames
import BullpenMac
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenPrograms
@testable import BullpenService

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

    private func run(_ job: JobID, _ worker: CommandWorker) async -> JobRun.Outcome {
        await makeRun(job, worker).run { false }
    }

    private func commandWorker(_ command: String...) -> CommandWorker {
        CommandWorker(
            command.count > 1 ? command : command + ["{into}", "{frame}"], frames: FrameSet([1, 2, 3, 4, 5]),
            setup: .init(
                command: [], directory: "/", environment: ["PATH": "/bin:/usr/bin"],
                log: home.appending(path: "log").path))
    }

    private func run(_ job: JobID, _ worker: PretendWorker, pauseAfter: Int = .max) async -> JobRun.Outcome {
        await makeRun(job, worker).run { await worker.rendered.count >= pauseAfter }
    }

    private func makeRun(_ job: JobID, _ worker: any FrameWorker) -> JobRun {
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
        let digest = try FrameDigest.of(["2.png"], in: output)
        try store.record(
            FrameRecord(
                job: job, frame: 2, state: .placing, files: ["2.png"], attempts: 1, digest: digest, at: Date()
            ))
        let later = PretendWorker()
        #expect(await run(job, later) == .finished)
        #expect(await later.rendered == [3])
        #expect(try store.frames(of: job).allSatisfy { $0.state == .done })
    }

    @Test(
        "A file that only has the right name after such a crash isn't taken for the frame, and stays",
        arguments: [tinyPNG, tinyPNG.dropLast(9)])
    func someoneElsesFileAfterCrash(_ theirs: Data) async throws {
        defer { remove() }
        let job = try add()
        _ = await run(job, PretendWorker(), pauseAfter: 1)
        try theirs.write(to: output.appending(path: "2.png"))
        // The service wrote this down and died before it looked at the folder.
        try store.record(
            FrameRecord(
                job: job, frame: 2, state: .placing, files: ["2.png"], attempts: 1, digest: "ours", at: Date()
            ))
        guard case .inTheWay(let reason) = await run(job, PretendWorker()) else {
            return #expect(Bool(false))
        }
        #expect(reason.contains("2.png"))
        #expect(try Data(contentsOf: output.appending(path: "2.png")) == theirs)
    }

    @Test("A frame that was finished while no service was running is used, not rendered again")
    func finishedAlone() async throws {
        defer { remove() }
        let job = try add()
        _ = await run(job, PretendWorker(), pauseAfter: 1)
        for (frame, isWhole) in [(2, true), (3, false)] {
            let staging = output.appending(path: ".bullpen/staging/\(store.id)-job\(job)-\(frame)")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try tinyPNG.write(to: staging.appending(path: "\(frame).png"))
            if isWhole { try Data().write(to: staging.appending(path: BlenderWorker.finishedMark)) }
        }
        let later = PretendWorker()
        #expect(await run(job, later) == .finished)
        #expect(await later.rendered == [3], "nobody knows whether all of frame 3 was saved")
        #expect(files == ["1.png", "2.png", "3.png"])
        #expect(BlenderWorker.finishedMark == FramePlacer.finishedMark)
    }

    @Test("A frame that was saved in full when the service ended just before the move is used")
    func endedBeforeTheMove() async throws {
        defer { remove() }
        let job = try add()
        _ = await run(job, PretendWorker(), pauseAfter: 1)
        let placer = FramePlacer(output: output)
        for (frame, isSame) in [(2, true), (3, false)] {
            let name = "\(store.id)-job\(job)-\(frame)"
            try tinyPNG.write(to: try placer.makeStagingFolder(for: name).appending(path: "\(frame).png"))
            try store.record(
                FrameRecord(
                    job: job, frame: frame, state: .placing, files: ["\(frame).png"], attempts: 1,
                    digest: isSame ? try placer.digest(name) : "something else", at: Date()))
        }
        let later = PretendWorker()
        #expect(await run(job, later) == .finished)
        #expect(await later.rendered == [3])
        #expect(files == ["1.png", "2.png", "3.png"])
    }

    @Test("Another queue's frame for a job with the same number isn't taken for ours, and stays")
    func otherQueue() async throws {
        defer { remove() }
        let job = try add()
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let theirs = try FramePlacer(output: output).makeStagingFolder(for: "0123abcd-job\(job)-2")
        try tinyPNG.write(to: theirs.appending(path: "theirs.png"))
        try Data().write(to: theirs.appending(path: FramePlacer.finishedMark))
        // This one is still rendering.
        let unfinished = try FramePlacer(output: output).makeStagingFolder(for: "0123abcd-job\(job)-3")
        let worker = PretendWorker()
        #expect(await run(job, worker) == .finished)
        #expect(await worker.rendered == [1, 2, 3])
        #expect(FileManager.default.fileExists(atPath: theirs.appending(path: "theirs.png").path))
        #expect(FileManager.default.fileExists(atPath: unfinished.path))
    }

    @Test("After a restart, something that isn't a file in place of a frame is rendered again")
    func linkInStagingAfterRestart() async throws {
        defer { remove() }
        let job = try add()
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let placer = FramePlacer(output: output)
        for frame in [1, 2] {
            let staging = try placer.makeStagingFolder(for: "\(store.id)-job\(job)-\(frame)")
            try FileManager.default.createSymbolicLink(
                atPath: staging.appending(path: "\(frame).png").path, withDestinationPath: "nowhere")
            if frame == 2 { try Data().write(to: staging.appending(path: FramePlacer.finishedMark)) }
        }
        try store.record(FrameRecord(job: job, frame: 1, state: .placing, files: [], attempts: 1, at: Date()))
        let worker = PretendWorker()
        #expect(await run(job, worker) == .finished)
        #expect(await worker.rendered == [1, 2, 3])
    }

    @Test(
        "Something that isn't a file in place of a frame is a failed try, not a reason to render it for ever")
    func linkInStaging() async throws {
        defer { remove() }
        let job = try add { $0.frames = FrameSet([1]) }
        let worker = commandWorker("/bin/sh", "-c", "ln -s nowhere \"$0/$1.png\"", "{into}", "{frame}")
        #expect(await run(job, worker) == .failed("Frame 1 failed"))
        #expect(try store.frames(of: job).first?.reason == "1.png is in the way. It isn't an ordinary file")
    }

    @Test("A finished frame that can't be looked at isn't taken for a missing one")
    func unreadableFrame() async throws {
        defer { remove() }
        let job = try add()
        let inside = output.appending(path: "beauty")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try tinyPNG.write(to: inside.appending(path: "1.png"))
        try store.record(
            FrameRecord(job: job, frame: 1, state: .done, files: ["beauty/1.png"], attempts: 1, at: Date()))
        chmod(inside.path, 0)
        let worker = PretendWorker()
        guard case .blocked(let reason) = await run(job, worker) else { return #expect(Bool(false)) }
        #expect(!reason.contains("own record"), "the reason is the folder")
        chmod(inside.path, 0o755)
        #expect(await worker.rendered.isEmpty)
        #expect(await run(job, worker) == .finished)
        #expect(await worker.rendered == [2, 3])
    }

    @Test("A frame that is rendered while the drive is too slow to read it is used later")
    func slowToRead() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        let folder = output
        let isBack = DispatchSemaphore(value: 0)
        await worker.afterEachFrame { frame in
            guard frame == 2 else { return }
            // Something else keeps the drive busy.
            _ = await DriveWork.shared.run(in: folder, patience: .milliseconds(1), wait: .init()) {
                isBack.wait()
            }
        }
        var rules = JobRun.Rules()
        rules.drivePatience = .seconds(1)
        let first = JobRun(job, store: store, worker: worker, rules: rules)
        #expect(await first.run { false } == .blocked("The drive with frames doesn't answer"))
        isBack.signal()
        let later = PretendWorker()
        #expect(await run(job, later) == .finished)
        #expect(await later.rendered == [3])
    }

    @Test("A scene that takes very long to read holds up neither the frames next to it nor the render")
    func slowScene() async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let scene = output.appending(path: "shot.blend")
        try Data("scene".utf8).write(to: scene)
        let isBack = DispatchSemaphore(value: 0)
        defer { isBack.signal() }
        _ = await DriveWork.shared.run(
            in: "Scene \(scene.standardized.path(percentEncoded: false))", patience: .milliseconds(1),
            wait: .init()
        ) { _ in isBack.wait() }
        var rules = JobRun.Rules()
        rules.drivePatience = .seconds(1)
        let job = try add()
        let running = JobRun(job, store: store, worker: PretendWorker(files: [scene.path]), rules: rules)
        #expect(await running.run { false } == .finished)
        // Nobody knows, so nothing is claimed.
        #expect(try store.frames(of: job).allSatisfy { $0.scene == nil })
    }

    @Test("Two jobs can render into the same folder at the same time")
    func sameFolder() async throws {
        defer { remove() }
        let (first, second) = (try add(), try add())
        let gate = Gate()
        let worker = PretendWorker(frames: "1")
        await worker.afterEachFrame { _ in await gate.wait() }
        let one = makeRun(first, worker)
        async let outcome = one.run { false }
        try await waitUntil("frame 1 is staged") { await gate.reached == 1 }
        #expect(await run(second, PretendWorker(frames: "7")) == .finished)
        await gate.open()
        #expect(await outcome == .finished)
        #expect(await worker.rendered == [1])
        #expect(files == ["1.png", "7.png"])
    }

    @Test("Staging that nobody needs any more is cleared")
    func clearsOldStaging() async throws {
        defer { remove() }
        let old = try add()
        try store.change(old) { $0.state = .cancelled }
        let staging = output.appending(path: ".bullpen/staging")
        for name in ["\(store.id)-job\(old)-4", "another-job\(old)-4"] {
            try FileManager.default.createDirectory(
                at: staging.appending(path: name), withIntermediateDirectories: true)
        }
        #expect(await run(try add(), PretendWorker()) == .finished)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path) == ["another-job\(old)-4"])
    }

    /// Files of somebody else with the names of these frames.
    private func putInTheWay(_ frames: Int...) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for frame in frames { try Data("mine".utf8).write(to: output.appending(path: "\(frame).png")) }
    }

    private func staged(_ frame: Int, of job: JobID) -> URL {
        output.appending(path: ".bullpen/staging/\(store.id)-job\(job)-\(frame)/\(frame).png")
    }

    @Test("A frame that was rendering when somebody asked for a new version isn't that version")
    func askedMeanwhile() async throws {
        defer { remove() }
        try putInTheWay(1)
        let job = try add()
        let store = store
        let worker = PretendWorker()
        await worker.afterEachFrame { frame in
            guard frame == 2 else { return }
            _ = try? store.change(job) {
                $0.findings.again = .init(frames: FrameSet([1]))
                ($0.findings.again!.new, $0.findings.again!.askedAt) = (FrameSet([1]), Date())
            }
        }
        guard case .inTheWay = await run(job, worker) else { return #expect(Bool(false)) }
        #expect(await worker.rendered == [1, 2, 1, 3])
        #expect(try store.job(job)?.findings.inTheWay == FrameSet([1]))
    }

    @Test("Chosen frames of a cancelled job don't make it forget what waits for its place")
    func rerenderAnother() async throws {
        defer { remove() }
        try putInTheWay(2)
        let job = try add()
        guard case .inTheWay = await run(job, PretendWorker()) else { return #expect(Bool(false)) }
        try store.change(job) {
            $0.findings.again = .init(frames: FrameSet([1]))
            $0.findings.again!.before = .init(state: .cancelled)
            $0.findings.again!.askedAt = Date()
        }
        #expect(await run(job, PretendWorker()) == .asBefore)
        #expect(try store.job(job)?.findings.inTheWay == FrameSet([2]))
        try store.change(job) { ($0.state, $0.endedAt) = (.cancelled, Date()) }
        let other = try add { $0.frames = FrameSet([7]) }
        #expect(await run(other, PretendWorker()) == .finished)
        #expect(FileManager.default.fileExists(atPath: staged(2, of: job).path))
    }

    @Test("Whatever somebody decides while the others render counts at the end", arguments: [true, false])
    func decidedMeanwhile(replaces: Bool) async throws {
        defer { remove() }
        try putInTheWay(1)
        let job = try add()
        let (store, file) = (store, output.appending(path: "1.png"))
        let worker = PretendWorker()
        await worker.afterEachFrame { frame in
            guard frame == 3 else { return }
            if replaces {
                _ = try? store.change(job) { $0.request.replaces = true }
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
        #expect(await run(job, worker) == .finished)
        #expect(await worker.rendered == [1, 2, 3])
        #expect(try ReplacedFrames.all(in: output).count == (replaces ? 1 : 0))
    }

    @Test("A file that all frames have in common beside their own holds nothing up until the end")
    func sharedFile() async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try tinyPNG.write(to: home.appending(path: "tiny.png"))
        let job = try add()
        let script = "cp \(home.appending(path: "tiny.png").path) \"$0/$1.png\"; echo $1 > \"$0/camera.json\""
        let running = makeRun(job, commandWorker("/bin/sh", "-c", script, "{into}", "{frame}"))
        guard case .inTheWay(let question) = await running.run(shouldPause: { false }) else {
            return #expect(Bool(false))
        }
        #expect(question.hasPrefix("Frames 2-5 are rendered, but camera.json"))
        try store.change(job) { $0.request.replaces = true }
        #expect(await running.run(shouldPause: { false }) == .finished)
    }

    @Test("Frames that all have the same file name are noticed at once", arguments: [true, false])
    func sameName(isThere: Bool) async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        if isThere { try Data("mine".utf8).write(to: output.appending(path: "out.png")) }
        try tinyPNG.write(to: home.appending(path: "tiny.png"))
        let job = try add { $0.frames = FrameSet(1...5) }
        let worker = commandWorker(
            "/bin/sh", "-c", "cp \(home.appending(path: "tiny.png").path) \"$0/out.png\"", "{into}", "{frame}"
        )
        #expect(
            await run(job, worker)
                == .failed(
                    "Frames 1-2 have the same file name, out.png. Put the frame number into the name, and add the job again"
                ))
        #expect(try store.frames(of: job).count == 2)
    }

    @Test("A leftover file is never overwritten, and holds up only its own frame")
    func existingFile() async throws {
        defer { remove() }
        try putInTheWay(2)
        let job = try add()
        let worker = PretendWorker()
        guard case .inTheWay(let reason) = await run(job, worker) else { return #expect(Bool(false)) }
        #expect(
            reason
                == "Frame 2 is rendered, but 2.png already exists. Move that file and resume the job, or replace it and keep the previous version:  bullpen resume \(job) --replace"
        )
        #expect(await worker.rendered == [1, 2, 3], "nobody has to come back in the night")
        #expect(try Data(contentsOf: output.appending(path: "2.png")) == Data("mine".utf8))
        #expect(try store.frames(of: job).map(\.state) == [.done, .placing, .done])
        #expect(try store.job(job)?.findings.inTheWay == FrameSet([2]))
        // Asking again changes nothing, and renders nothing twice.
        let again = PretendWorker()
        #expect(await run(job, again) == .inTheWay(reason))
        // Once the person has moved their file away, the frame that is waiting takes its place.
        try FileManager.default.removeItem(at: output.appending(path: "2.png"))
        #expect(await run(job, again) == .finished)
        #expect(await again.rendered.isEmpty)
        #expect(try store.job(job)?.findings.inTheWay == nil)
    }

    @Test("Replacing what is in the way keeps every one of the previous files")
    func replaceSeveral() async throws {
        defer { remove() }
        try putInTheWay(1, 3)
        let job = try add()
        let worker = PretendWorker()
        guard case .inTheWay(let reason) = await run(job, worker) else { return #expect(Bool(false)) }
        #expect(
            reason.hasPrefix(
                "Frames 1,3 are rendered, but 2 files with the same names already exist, starting with 1.png. Move those files"
            ))
        try store.change(job) { $0.request.replaces = true }
        #expect(await run(job, worker) == .finished)
        #expect(await worker.rendered == [1, 2, 3])
        #expect(try ReplacedFrames.all(in: output).flatMap(\.files).sorted() == ["1.png", "3.png"])
    }

    @Test("A break in between doesn't lose what waits, and a file that is gone by then doesn't hold it up")
    func waitsThroughBreaks() async throws {
        defer { remove() }
        try putInTheWay(1, 2)
        let job = try add()
        let worker = PretendWorker()
        let running = makeRun(job, worker)
        #expect(await running.run { await worker.rendered.count >= 2 } == .paused)
        #expect(try store.job(job)?.findings.inTheWay == FrameSet([1, 2]))
        #expect(await running.run { await worker.rendered.count >= 2 } == .paused)
        for frame in [1, 2] {
            #expect(FileManager.default.fileExists(atPath: staged(frame, of: job).path), "\(frame)")
        }
        try FileManager.default.removeItem(at: output.appending(path: "1.png"))
        guard case .inTheWay(let reason) = await running.run(shouldPause: { false }) else {
            return #expect(Bool(false))
        }
        #expect(reason.hasPrefix("Frame 2 is rendered") && files == ["1.png", "2.png", "3.png"])
        #expect(await worker.rendered == [1, 2, 3])
        #expect(try store.job(job)?.findings.inTheWay == FrameSet([2]))
    }

    @Test("A test frame that can't get into its place is asked about before the rest")
    func testFrameInTheWay() async throws {
        defer { remove() }
        try putInTheWay(2)
        let job = try add { $0.testFrames = FrameSet([2]) }
        let worker = PretendWorker()
        guard case .inTheWay = await run(job, worker) else { return #expect(Bool(false)) }
        #expect(await worker.rendered == [2])
        try store.change(job) { $0.request.replaces = true }
        #expect(await run(job, worker) == .needsApproval)
    }

    @Test("What the owner should know about the scene is in the log once, however often it loads")
    func sceneWarnings() async throws {
        defer { remove() }
        var facts = SceneFacts()
        facts.unbaked = ["Cape"]
        let job = try add()
        for pauseAfter in [1, .max] {
            _ = await run(job, PretendWorker(facts: facts), pauseAfter: pauseAfter)
        }
        let log = try store.events(of: job).map(\.text).filter { $0.contains("isn't baked: Cape") }
        #expect(log.count == 1)
    }

    @Test("New test frames come from the scene as it is now, and somebody is asked again")
    func newTestFrames() async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let scene = output.appending(path: "shot.blend")
        try Data("evening".utf8).write(to: scene)
        let job = try add { $0.testFrames = FrameSet([2]) }
        let worker = PretendWorker(files: [scene.path])
        #expect(await run(job, worker) == .needsApproval)
        try Data("morning".utf8).write(to: scene)
        try store.change(job) {
            $0.findings.again = .init(frames: FrameSet([2]))
            ($0.findings.again!.new, $0.findings.again!.askedAt) = (FrameSet([2]), Date())
        }
        #expect(await run(job, worker) == .needsApproval)
        #expect(await worker.rendered == [2, 2])
        #expect(try store.frames(of: job).map(\.scene) == [SceneVersion.of(files: [scene]).id])
    }

    @Test("What waits for its place survives another job in the same folder, for two weeks after a cancel")
    func keptForResume() async throws {
        defer { remove() }
        try putInTheWay(2)
        let first = try add()
        guard case .inTheWay = await run(first, PretendWorker()) else { return #expect(Bool(false)) }
        let staged = staged(2, of: first)
        // In a queue of an older version, only the frame itself says that it waits.
        try store.change(first) { $0.findings.inTheWay = nil }
        for (ended, isThere) in [(-86400.0, true), (-15 * 86400, false)] {
            try store.change(first) {
                ($0.state, $0.endedAt) = (.cancelled, Date().addingTimeInterval(ended))
            }
            let other = try add { $0.frames = FrameSet([isThere ? 7 : 8]) }
            #expect(await run(other, PretendWorker()) == .finished)
            #expect(FileManager.default.fileExists(atPath: staged.path) == isThere)
        }
    }

    @Test("Pictures that are there before the first frame are counted, and its own never are")
    func framesThere() async throws {
        defer { remove() }
        try putInTheWay(2, 3, 900)
        try Data().write(to: output.appending(path: "notes.txt"))
        let job = try add()
        guard case .inTheWay = await run(job, PretendWorker(), pauseAfter: 3) else {
            return #expect(Bool(false))
        }
        #expect(try store.job(job)?.findings.framesThere == FramesThere(count: 2, example: "2.png"))
        let clean = try add { $0.folder = output.appending(path: "new").path }
        #expect(await run(clean, PretendWorker(), pauseAfter: 1) == .paused)
        #expect(await run(clean, PretendWorker()) == .finished)
        #expect(try store.job(clean)?.findings.framesThere == nil)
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
        #expect(await run(job, worker) == .failed("Frame 2 failed, but all the others finished"))
        #expect(await worker.rendered.filter { $0 == 2 }.count == 4)
        #expect(files == ["1.png", "3.png"])
    }

    @Test("A job can pause before a frame is tried again, and the tries still count")
    func pausesBeforeRetry() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        await worker.on(2, .crash)
        await worker.always(3, .crash)
        let jobRun = makeRun(job, worker)
        var pauses = 0
        while await jobRun.run(shouldPause: { jobRun.isRetrying }) == .paused {
            pauses += 1
            guard pauses < 10 else { break }
        }
        #expect(pauses == 4, "once for frame 2, and before each of the 3 retries of frame 3")
        #expect(await worker.rendered == [1, 2, 2, 3, 3, 3, 3])
        #expect(try store.frames(of: job).map(\.state) == [.done, .done, .failed])
        #expect(try store.frames(of: job).map(\.attempts) == [1, 2, 4])
    }

    @Test("Only real failures use up tries, and resuming gives new ones")
    func whatCounts() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        await worker.always(1, .crash)
        var rules = JobRun.Rules()
        rules.pauseBeforeRetry = .zero
        rules.tooLittleSpace = .max
        for _ in 1...5 {
            let full = await JobRun(job, store: store, worker: worker, rules: rules).run { false }
            guard case .blocked = full else { return #expect(Bool(false), "\(full)") }
        }
        #expect(try store.job(job)?.findings.failedTries == nil, "the full drive was the reason")

        let stopped = makeRun(job, worker)
        #expect(await stopped.run(shouldPause: { stopped.isRetrying }) == .paused)
        #expect(try store.job(job)?.findings.failedTries == [1: 1])
        try store.change(job) { ($0.state, $0.findings.failedStarts) = (.paused, 2) }
        let engine = try Engine(store: store, mac: PretendMac()) { _ in
            PretendJob("shot", frames: 1, isHeld: true, counter: Counter())
        }
        try await engine.resume(job)
        let found = try #require(try store.job(job)?.findings)
        #expect(found.failedTries == nil && found.failedStarts == nil)
        try await engine.cancel(job)
    }

    @Test("Starts that failed count across pauses, until the program starts")
    func failedStarts() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        let jobRun = makeRun(job, worker)
        await worker.onOpening(.ended(.exited(1)), .ended(.exited(1)))
        #expect(await jobRun.run(shouldPause: { jobRun.isRetrying }) == .paused)
        #expect(try store.job(job)?.findings.failedStarts == 1)
        #expect(await jobRun.run(shouldPause: { jobRun.isRetrying }) == .paused)
        #expect(try store.job(job)?.findings.failedStarts == 2)
        #expect(await jobRun.run { false } == .finished)
        #expect(try store.job(job)?.findings.failedStarts == nil)
    }

    @Test("A program that has to start again between two tries doesn't make them count from the beginning")
    func triesAcrossStarts() async throws {
        defer { remove() }
        let job = try add()
        let worker = SlowStarter()
        let jobRun = makeRun(job, worker)
        var runs = 0
        while await jobRun.run(shouldPause: { await worker.hasJustFailedToStart }) == .paused, runs < 10 {
            runs += 1
        }
        #expect(await worker.tries == 4)
        #expect(try store.frames(of: job).first?.state == .failed)
        #expect(try store.job(job)?.findings.failedTries?.isEmpty != false)
    }

    @Test("A quick job goes in between the frames of a long one, and both come out complete")
    func quickJobInBetween() async throws {
        defer { remove() }
        let (long, short) = (PretendWorker(frames: "1-20"), PretendWorker(frames: "1-2"))
        let gate = Gate()
        // Each frame takes a minute, so the long render has more ahead of it than a quick job may take.
        let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        await long.afterEachFrame { frame in
            time.withLock { $0 += 60 }
            if frame == 3 { await gate.wait() }
        }
        let engine = try Engine(store: store, mac: PretendMac(), clock: clock) { [store] job in
            JobRun(
                job.id, store: store, worker: job.request.name == "long" ? long : short, startOfMac: nil,
                clock: clock)
        }
        let host = try await engine.add(
            JobRecord.Request(
                name: "long", command: ["blender", "-b", "a.blend", "-a"], directory: "/", environment: [:],
                sender: Sender(name: "Script"), folder: home.appending(path: "long").path, workload: .gpu,
                memoryBytes: 1 << 20, expectedSeconds: 7200, waitsFor: [], allowPauses: true))
        try await waitUntil("frame 3 renders") { await gate.reached == 1 }
        let quick = try await engine.add(
            JobRecord.Request(
                name: "quick", command: ["blender", "-b", "b.blend", "-a"], directory: "/", environment: [:],
                sender: Sender(name: "Script"), folder: home.appending(path: "quick").path, workload: .gpu,
                memoryBytes: 1 << 20, expectedSeconds: 10, waitsFor: [], allowPauses: true))
        #expect(await engine.state(of: quick).reason == "Runs after the current frame of long")
        await gate.open()
        try await waitUntil("both are done") {
            try [host, quick].allSatisfy { try store.job($0.id)?.state == .finished }
        }
        #expect(await long.rendered == Array(1...20))
        #expect(await short.rendered == [1, 2])
        let events = try store.events(of: host.id).map(\.text)
        let pause = try #require(events.firstIndex(of: "Paused for quick"))
        #expect(events[pause - 1].hasPrefix("Frame 3 finished") && events[pause + 1] == "Resumed")
        for (name, count) in [("long", 20), ("quick", 2)] {
            let files = try FileManager.default.contentsOfDirectory(
                atPath: home.appending(path: name).path
            ).filter { $0.hasSuffix(".png") }
            #expect(files.count == count)
        }
    }

    @Test("When nothing works, it stops instead of trying every frame")
    func hopeless() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker(frames: "1-100")
        for frame in 1...100 { await worker.always(frame, .fail("No such texture")) }
        guard case .failed(let reason) = await run(job, worker) else { return #expect(Bool(false)) }
        #expect(reason == "The last 3 frames all failed. No such texture")
        #expect(await worker.rendered.count == 12)
    }

    @Test("It also stops when the frames that don't work come one at a time")
    func hopelessAcrossPauses() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker(frames: "1-100")
        for frame in 1...100 { await worker.always(frame, .fail("No such texture")) }
        for frame in 1...2 { #expect(await run(job, worker, pauseAfter: frame * 4) == .paused) }
        guard case .failed = await run(job, worker) else { return #expect(Bool(false)) }
        #expect(await worker.rendered.count == 12)
    }

    @Test("A render program that isn't there fails the job at once, with its name")
    func missingProgram() async throws {
        defer { remove() }
        #expect(
            await run(try add(), commandWorker("/no/such/renderer"))
                == .failed("/no/such/renderer wasn't found"))
    }

    @Test("A full drive stops the job until there is room, and leaves nothing behind")
    func fullDrive() async throws {
        let image = home.appending(path: "drive.dmg").path
        let drive = home.appending(path: "drive")
        func shell(_ line: String) throws -> Bool {
            // A drive can be busy for a moment, because macOS looks at every new one.
            for _ in 0..<20 {
                let shell = Process()
                shell.executableURL = URL(filePath: "/bin/sh")
                shell.arguments = ["-c", line]
                try shell.run()
                shell.waitUntilExit()
                if shell.terminationStatus == 0 { return true }
                guard shell.terminationStatus == EBUSY else { return false }
                usleep(500_000)
            }
            return false
        }
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        try #require(try shell("hdiutil create -quiet -size 12m -fs APFS -volname Test '\(image)'"))
        try #require(
            try shell("hdiutil attach -quiet -nobrowse -mountpoint '\(drive.path)' '\(image)'"))
        defer {
            _ = try? shell("hdiutil detach -quiet -force '\(drive.path)'")
            remove()
        }
        let job = try add { $0.folder = drive.appending(path: "out").path }
        let worker = commandWorker(
            "/bin/sh", "-c", "dd if=/dev/zero of=\"$0/$1.png\" bs=1m count=40", "{into}", "{frame}")
        #expect(await run(job, worker) == .blocked("The drive with out is full"))
        #expect(try store.frames(of: job).isEmpty)
        let staging = drive.appending(path: "out/.bullpen/staging")
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    @Test("Interrupted while the scene loads, the program ends and isn't opened again")
    func interruptWhileLoading() async throws {
        defer { remove() }
        let program = home.appending(path: "blender")
        let count = home.appending(path: "count")
        try "#!/bin/sh\necho opened >> '\(count.path)'\nexec sleep 30\n"
            .write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let worker = BlenderWorker(
            try BlenderCommand([program.path, "-b", "x.blend", "-a"]), driver: "/driver.py",
            directory: home.path, environment: ["PATH": "/bin:/usr/bin"],
            log: home.appending(path: "log").path)
        let running = makeRun(try add(), worker)
        let outcome = Task { await running.run { false } }
        func opened() -> Int {
            ((try? String(contentsOf: count, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        try await waitUntil("it opened") { opened() == 1 }
        await running.interrupt()
        #expect(await outcome.value == .interrupted)
        #expect(opened() == 1)
        #expect(await worker.program == nil)
    }

    @Test(
        "An interrupt doesn't wait for the pause before the next try, and there is none",
        arguments: [PretendWorker.Behavior.crash, .fail("Out of memory")])
    func interruptWhileResting(_ behavior: PretendWorker.Behavior) async throws {
        defer { remove() }
        let worker = PretendWorker()
        await worker.always(1, behavior)
        var rules = JobRun.Rules()
        rules.pauseBeforeRetry = .seconds(600)
        let running = JobRun(try add(), store: store, worker: worker, rules: rules)
        let outcome = Task { await running.run { false } }
        try await waitUntil("it failed once") { await worker.rendered == [1] }
        try await settle()
        await running.interrupt()
        #expect(await outcome.value == .interrupted)
        #expect(await worker.rendered == [1])
        #expect(await worker.opened == 1)
    }

    @Test("An interrupt is noticed at whatever moment it comes")
    func interruptAnyTime() async throws {
        defer { remove() }
        var rules = JobRun.Rules()
        rules.pauseBeforeRetry = .seconds(600)
        for delay in 0..<40 {
            let worker = PretendWorker()
            await worker.always(1, delay.isMultiple(of: 2) ? .crash : .fail("Out of memory"))
            let job = try add { $0.folder = output.appending(path: "\(delay)").path }
            let running = JobRun(job, store: store, worker: worker, rules: rules)
            let outcome = Task { await running.run { false } }
            try await Task.sleep(for: .microseconds(delay * 500))
            await running.interrupt()
            #expect(await outcome.value == .interrupted)
        }
    }

    @Test("Interrupted during a move that can't finish, the frame is kept and used later")
    func cutOffMove() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        let folder = output
        func lock(_ isLocked: Bool) throws {
            try FileManager.default.setAttributes(
                [.posixPermissions: isLocked ? 0o555 : 0o755], ofItemAtPath: folder.path)
        }
        await worker.afterEachFrame { frame in
            // Frame 2 is rendered, and can't leave the hidden folder.
            if frame == 2 {
                try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
            }
        }
        guard case .blocked = await run(job, worker) else { return #expect(Bool(false)) }
        #expect(try store.frames(of: job).map(\.state) == [.done, .placing])
        try lock(false)
        let later = PretendWorker()
        #expect(await run(job, later) == .finished)
        #expect(await later.rendered == [3])
        #expect(files == ["1.png", "2.png", "3.png"])
    }

    @Test("A drive that isn't connected is noticed before anything starts")
    func missingDrive() async throws {
        defer { remove() }
        let worker = PretendWorker()
        let job = try add { $0.folder = "/Volumes/bullpen-not-connected/out" }
        #expect(await run(job, worker) == .blocked("The drive bullpen-not-connected isn't connected"))
        #expect(await worker.opened == 0)
    }

    @Test("A frame of another size than the scene's is rendered again")
    func wrongSize() async throws {
        defer { remove() }
        for (width, isSure, outcome) in [(1, true, true), (2, true, false), (2, false, true)] {
            var facts = SceneFacts()
            facts.width = width
            facts.height = 1
            facts.isSizeOfEveryFile = isSure
            let job = try add { $0.folder = output.appending(path: "\(width)-\(isSure)").path }
            let result = await run(job, PretendWorker(frames: "1", folder: nil, facts: facts))
            #expect((result == .finished) == outcome)
        }
    }

    @Test("A format that can't be checked is marked, so nobody takes it for checked")
    func uncheckedFormat() async throws {
        defer { remove() }
        let job = try add { $0.frames = FrameSet([1]) }
        let worker = commandWorker("/bin/sh", "-c", "echo '#?RADIANCE' > \"$0/$1.hdr\"", "{into}", "{frame}")
        #expect(await run(job, worker) == .finished)
        #expect(try store.frames(of: job).map(\.isChecked) == [false])
        let other = try add { $0.folder = output.appending(path: "png").path }
        _ = await run(other, PretendWorker())
        #expect(try store.frames(of: other).allSatisfy(\.isChecked))
    }

    /// Holds the lock of an output folder, which stands for a drive that doesn't answer.
    private func stick(_ folder: URL) throws -> Int32 {
        let hidden = folder.appending(path: ".bullpen")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        let lock = open(hidden.appending(path: "lock").path, O_RDWR | O_CREAT, 0o644)
        try #require(flock(lock, LOCK_EX) == 0)
        return lock
    }

    private func gpuRequest(_ name: String) throws -> JobRecord.Request {
        JobRecord.Request(
            name: name, command: ["blender", "-b", "shot.blend", "-a"], directory: "/", environment: [:],
            sender: Sender(name: "Script"),
            folder: home.appending(path: name).path, workload: .gpu, memoryBytes: 1 << 20, waitsFor: [],
            allowPauses: true)
    }

    @Test(
        "A drive that doesn't answer gives the GPU back after a while, and at once when the job is cancelled",
        arguments: [true, false])
    func stuckDrive(_ isCancelled: Bool) async throws {
        defer { remove() }
        let lock = try stick(home.appending(path: "stuck"))
        let engine = try Engine(store: store, mac: PretendMac()) { [store] job in
            var rules = JobRun.Rules()
            rules.drivePatience = isCancelled ? .seconds(600) : .milliseconds(300)
            return JobRun(job.id, store: store, worker: PretendWorker(), rules: rules)
        }
        let stuck = try await engine.add(try gpuRequest("stuck"))
        let free = try await engine.add(try gpuRequest("free"))
        #expect(try store.job(free.id)?.state == .waiting)
        try await settle()
        if isCancelled { try await engine.cancel(stuck.id) }
        // On a busy Mac even a good drive can take longer than this test allows, and its job is set aside.
        func isFinished(_ id: JobID) async throws -> Bool {
            let job = try #require(try store.job(id))
            if await engine.state(of: job).state == .paused { try await engine.resume(id) }
            return job.state == .finished
        }
        try await waitUntil("the other one finishes") { try await isFinished(free.id) }
        if !isCancelled {
            let state = await engine.state(of: try #require(try store.job(stuck.id)))
            #expect(state.state == .paused)
            #expect(state.reason == "The drive with stuck doesn't answer")
        }
        close(lock)
        if !isCancelled {
            try await waitUntil("it finishes too") { try await isFinished(stuck.id) }
        }
        try await waitUntil("nothing is left") { await !engine.isBusy }
    }

    @Test("A drive that stops answering in the middle of a frame costs no frame")
    func stuckWhilePlacing() async throws {
        defer { remove() }
        let job = try add()
        let worker = PretendWorker()
        let lock = Shared<Int32>(-1)
        let folder = output
        await worker.afterEachFrame { frame in
            guard frame == 2 else { return }
            lock.withLock {
                $0 = open(folder.appending(path: ".bullpen/lock").path, O_RDWR)
                _ = flock($0, LOCK_EX)
            }
        }
        var rules = JobRun.Rules()
        rules.drivePatience = .seconds(1)
        let first = JobRun(job, store: store, worker: worker, rules: rules)
        #expect(await first.run { false } == .blocked("The drive with frames doesn't answer"))
        #expect(await !worker.isOpen, "its program must not keep the GPU")
        close(lock.withLock { $0 })
        let later = PretendWorker()
        #expect(await run(job, later) == .finished)
        #expect(await later.rendered == [3])
        #expect(files == ["1.png", "2.png", "3.png"])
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

    @Test("If no test frame is there to look at, or the job would end anyway, nobody is asked")
    func nothingToApprove() async throws {
        defer { remove() }
        let bad = PretendWorker()
        await bad.always(2, .crash)
        let job = try add { $0.testFrames = try FrameSet(parsing: "2") }
        let end = await run(job, bad)
        guard case .failed(let reason) = end else {
            Issue.record("\(end)")
            return
        }
        #expect(reason.hasPrefix("All test frames failed. "))
        #expect(await !bad.rendered.contains(1), "the rest doesn't start")
        // Frame 1 is fine, and then three in a row aren't.
        for frame in 2...4 { await bad.always(frame, .crash) }
        let other = try add {
            ($0.frames, $0.testFrames) = (FrameSet(1...9), FrameSet(1...4))
            $0.folder = output.appending(path: "b").path
        }
        let last = await run(other, bad)
        guard case .failed(let why) = last else {
            Issue.record("\(last)")
            return
        }
        #expect(why.hasPrefix("The last 3 frames all failed. "))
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

@Suite("Running a whole command", .timeLimit(.minutes(1)))
struct CommandRunTests {
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    private func remove() { try? FileManager.default.removeItem(at: folder) }

    private func run(_ script: String, pause: Duration = .zero, directory: String? = nil) -> CommandRun {
        CommandRun(
            .init(
                command: ["/bin/sh", "-c", script], directory: directory ?? folder.path,
                environment: ["PATH": "/bin:/usr/bin"], log: folder.appending(path: "log").path),
            pauseBeforeRetry: pause)
    }
    private func tries() -> Int {
        ((try? String(contentsOf: folder.appending(path: "log"), encoding: .utf8)) ?? "")
            .split(separator: "\n").count
    }

    @Test("It is tried again until it works, and gives up after 3 retries")
    func retries() async {
        defer { remove() }
        let works = run("echo try; [ $(wc -l < log) -ge 2 ]")
        #expect(await works.run(willRun: { _ in }, shouldPause: { false }) == .finished)
        #expect(tries() == 2)
        let never = run("echo try; exit 5")
        #expect(
            await never.run(willRun: { _ in }, shouldPause: { false })
                == .failed("The render program quit with code 5"))
        #expect(tries() == 6)
    }

    @Test("It can pause before it is tried again, and the tries still count")
    func pausesBeforeRetry() async {
        defer { remove() }
        let never = run("echo try; exit 5")
        let asked = Shared(0)
        // It asks once before it starts. Every second answer sends it to wait.
        func next() async -> JobRun.Outcome {
            let shouldPause: @Sendable () async -> Bool = {
                asked.withLock {
                    $0 += 1
                    return $0.isMultiple(of: 2)
                }
            }
            return await never.run(willRun: { _ in }, shouldPause: shouldPause)
        }
        var outcome = await next()
        for _ in 0..<9 where outcome == .paused { outcome = await next() }
        #expect(outcome == .failed("The render program quit with code 5"))
        #expect(tries() == 4)
    }

    @Test(
        "Interrupted while it runs or before the next try, it stops for good",
        arguments: ["exec sleep 30", "exit 1"])
    func interrupt(_ script: String) async throws {
        defer { remove() }
        let command = run("echo try; " + script, pause: .seconds(600))
        let outcome = Task { await command.run(willRun: { _ in }, shouldPause: { false }) }
        try await waitUntil("it ran") { tries() == 1 }
        try await settle()
        await command.interrupt()
        #expect(await outcome.value == .interrupted)
        #expect(await command.run(willRun: { _ in }, shouldPause: { false }) == .interrupted)
        #expect(tries() == 1)
    }

    @Test("What a failed try left running is gone before the next one starts")
    func failedWithChildren() async throws {
        defer { remove() }
        let command = run("sleep 30 & echo $!; exit 1")
        guard case .failed = await command.run(willRun: { _ in }, shouldPause: { false }) else {
            return #expect(Bool(false))
        }
        let log = try String(contentsOf: folder.appending(path: "log"), encoding: .utf8)
        let children = log.split(separator: "\n").compactMap { pid_t($0) }
        #expect(children.count == 4)
        #expect(children.allSatisfy { ProcessTable.identity(of: $0) == nil })
    }

    @Test("A script that starts its renderer in the background runs until the renderer ends")
    func rendererInBackground() async throws {
        defer { remove() }
        let command = run("(sleep 1; echo rendered) & exit 0")
        #expect(await command.run(willRun: { _ in }, shouldPause: { false }) == .finished)
        #expect(try String(contentsOf: folder.appending(path: "log"), encoding: .utf8) == "rendered\n")
    }

    @Test("Without its folder it waits, because a drive may come back")
    func missingFolder() async {
        defer { remove() }
        let command = run("echo try", directory: folder.appending(path: "gone").path)
        guard case .blocked = await command.run(willRun: { _ in }, shouldPause: { false }) else {
            return #expect(Bool(false))
        }
    }
}

@Suite("Reading this Mac for the queue")
struct ThisMacTests {
    private func process(_ pid: Int32, parent: Int32 = 1, group: Int32, name: String = "tool")
        -> RunningProcess
    {
        RunningProcess(
            identity: ProcessIdentity(pid: pid, startedAt: 1), parent: parent, group: group,
            executable: "/bin/\(name)", arguments: [name, "-b", "shot.blend", "-a"], footprint: Int64(pid))
    }

    @Test("Bullpen's own programs, also from before a restart, aren't counted as someone else's")
    func ours() {
        let table = ProcessTable([
            process(10, group: 10, name: "Blender"), process(20, group: 20, name: "Blender"),
            // A script that asked for a turn, inside the group of its terminal.
            process(30, group: 5), process(31, parent: 30, group: 5, name: "Blender"),
        ])
        func read(ours: [Int32], leftOver: [Int32]) -> MacReading {
            ThisMac.reading(
                of: table, memory: (100, 50), ours: Set(ours.map { ProcessIdentity(pid: $0, startedAt: 1) }),
                leftOver: Set(leftOver.map { ProcessIdentity(pid: $0, startedAt: 1) }))
        }
        #expect(read(ours: [], leftOver: []).outsideGPUJobs.count == 3)
        #expect(read(ours: [10, 30], leftOver: [20, 99]).outsideGPUJobs.isEmpty)
        let reading = read(ours: [10, 30], leftOver: [20, 99])
        #expect(reading.stillRunning.map(\.pid) == [20])
        #expect(
            reading.memory == [
                ProcessIdentity(pid: 10, startedAt: 1): 10, ProcessIdentity(pid: 20, startedAt: 1): 20,
                ProcessIdentity(pid: 30, startedAt: 1): 61,
            ])
    }

    @Test("Free space is known soon after the first question, and unknown for a drive that isn't there")
    func freeSpace() async throws {
        let mac = ThisMac()
        let folder = FileManager.default.temporaryDirectory.appending(path: "not/there/yet").path
        try await waitUntil("it is known") { mac.freeSpace(at: folder) ?? 0 > 0 }
        _ = mac.freeSpace(at: "/Volumes/bullpen-not-connected/out")
        try await settle()
        #expect(mac.freeSpace(at: "/Volumes/bullpen-not-connected/out") == nil)
    }
}

/// Crashes with every frame, and then needs two tries to start again.
private actor SlowStarter: FrameWorker {
    let program: ChildProcess? = nil
    private(set) var tries = 0
    private(set) var hasJustFailedToStart = false
    private var hasCrashed = false

    func open(willRun: @escaping ChildProcess.WillRun) async throws -> SceneFacts {
        hasJustFailedToStart = hasCrashed
        hasCrashed = false
        if hasJustFailedToStart { throw FrameFailure.ended(.exited(1)) }
        var facts = SceneFacts(files: [])
        facts.frames = FrameSet([1])
        return facts
    }
    func render(
        _ frame: Int, into folder: String, progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws {
        tries += 1
        hasCrashed = true
        throw FrameFailure.ended(.signaled(SIGABRT))
    }
    func close() {}
    func interrupt() {}
}
