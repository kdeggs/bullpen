import BullpenCore
import BullpenFrames
import BullpenPrograms
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

/// Chosen frames render again, and nothing else changes.
@Suite("Rendering chosen frames again", .timeLimit(.minutes(1)))
struct RerenderTests {
    private let home: URL
    private let output: URL
    private let store: Store
    private let workers = Shared([PretendWorker]())
    /// The program of the next run, if a test wants it to do something special.
    private let next = Shared<PretendWorker?>(nil)

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        output = home.appending(path: "frames")
        store = try Store(folder: home.appending(path: "service"))
    }
    private func remove() { try? FileManager.default.removeItem(at: home) }

    private func engine(_ settings: Settings = Settings()) throws -> Engine {
        try Engine(store: store, mac: PretendMac(), settings: settings) { [store, workers, next] job in
            let worker = next.withLock { one in
                defer { one = nil }
                return one ?? PretendWorker(frames: "1-6")
            }
            workers.withLock { $0.append(worker) }
            var rules = JobRun.Rules()
            rules.pauseBeforeRetry = .zero
            return JobRun(job.id, store: store, worker: worker, rules: rules)
        }
    }
    private func request(_ frames: FrameSet? = FrameSet(1...6)) -> JobRecord.Request {
        JobRecord.Request(
            name: "shot", command: ["render"], directory: "/", environment: [:], sender: Sender(name: "You"),
            folder: output.path, frames: frames, workload: .gpu, memoryBytes: 1 << 20, waitsFor: [],
            allowPauses: true)
    }
    private func ended(_ id: JobID, _ state: JobRecord.State) async throws -> JobRecord {
        try await waitUntil("the job is \(state)") {
            let job = try store.job(id)
            return job?.state == state && job?.findings.program == nil
        }
        return try #require(try store.job(id))
    }
    private func rendered() async -> [Int] { await workers.withLock { $0.last }?.rendered ?? [] }
    private func done(_ id: JobID) throws -> [Int] {
        try store.frames(of: id).filter { $0.state == .done }.map(\.frame)
    }
    /// As a job is once it was cancelled, or its frames failed.
    private func job(_ engine: Engine, done: ClosedRange<Int>, failed: [Int] = [], _ state: JobRecord.State)
        async throws -> JobID
    {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let job = try store.add(request(), at: Date())
        try store.change(job.id) {
            ($0.state, $0.endedAt, $0.startedAt) = (state, Date(), Date())
            $0.reason = state == .failed ? "The last 3 frames all failed" : nil
        }
        for frame in done {
            try Data("version 1 of \(frame)".utf8).write(to: output.appending(path: "\(frame).png"))
            try store.record(
                FrameRecord(
                    job: job.id, frame: frame, state: .done, files: ["\(frame).png"], seconds: 5, attempts: 1,
                    digest: try FrameDigest.of(["\(frame).png"], in: output), at: Date()))
        }
        for frame in failed {
            try store.record(
                FrameRecord(
                    job: job.id, frame: frame, state: .failed, files: [], attempts: 4, reason: "It crashed",
                    at: Date()))
        }
        return job.id
    }
    private func text(_ frame: Int) -> String? {
        try? String(contentsOf: output.appending(path: "\(frame).png"), encoding: .utf8)
    }

    @Test("A cancelled job renders only the chosen frames, stays cancelled, and can still go on later")
    func cancelledJob() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...3, .cancelled)
        try await engine.rerender(job, FrameSet([2]))
        _ = try await ended(job, .cancelled)
        #expect(await rendered() == [2])
        #expect(text(1) == "version 1 of 1" && text(2) == nil && text(3) == "version 1 of 3")
        #expect(try store.job(job)?.findings.again == nil)
        let report = try await engine.report(try #require(store.job(job))) { _ in "" }
        #expect(report.took == nil, "it did nothing in between")
        #expect(try store.frames(of: job, .rerendered) == FrameSet([2]))
        try await engine.resume(job)
        _ = try await ended(job, .finished)
        #expect(await rendered() == [4, 5, 6])
    }

    @Test("Frames that somebody took away after the job had finished don't come back unasked")
    func movedAway() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        for frame in 3...5 { try FileManager.default.removeItem(at: output.appending(path: "\(frame).png")) }
        try await engine.rerender(job, FrameSet([2]))
        _ = try await ended(job, .finished)
        #expect(await rendered() == [2])
        #expect(try done(job) == [1, 2, 3, 4, 5, 6])
        try await engine.rerender(job, FrameSet([4]))
        _ = try await ended(job, .finished)
        #expect(await rendered() == [4])
    }

    @Test("A frame outside the range that the scene has now renders once, and the job keeps its frames")
    func shorterScene() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        try store.change(job) {
            $0.request.frames = nil
            $0.findings.scene = SceneFacts(files: [])
            $0.findings.scene?.frames = FrameSet(1...6)
        }
        next.withLock { $0 = PretendWorker(frames: "1-2") }
        try await engine.rerender(job, FrameSet([4]))
        let after = try await ended(job, .finished)
        try await settle()
        #expect(await rendered() == [4])
        #expect(workers.withLock { $0.count } == 1 && after.frames == FrameSet(1...6))
    }

    @Test("What a cancelled re-render left over isn't rendered with the next one")
    func leftOver() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        let slow = PretendWorker(frames: "1-6")
        let (gate, reached) = (Gate(), Gate())
        await slow.afterEachFrame { _ in
            await reached.open()
            await gate.wait()
        }
        next.withLock { $0 = slow }
        try await engine.rerender(job, FrameSet([4, 5]))
        await reached.wait()
        try await engine.cancel(job)
        await gate.open()
        // The run still ends its last step after the job is cancelled.
        try await waitUntil("nothing goes on any more") { await !engine.isBusy }
        let cancelled = try await ended(job, .cancelled)
        #expect(cancelled.framesAgain == nil)
        let report = try await engine.report(cancelled, isDetailed: true) { _ in "" }
        #expect(report.framesDone == 6 && report.details?.framesAgain == nil)
        try await engine.rerender(job, FrameSet([1]))
        _ = try await ended(job, .finished)
        #expect(await rendered() == [1])
        // What was saved when somebody stopped it isn't the answer to a later question.
        try await engine.rerender(job, FrameSet([4]))
        _ = try await ended(job, .finished)
        #expect(await rendered() == [4])
    }

    @Test("Asked again while the frame is rendering, it renders once more, because that one began too early")
    func askedTwice() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        let worker = PretendWorker(frames: "1-6")
        await worker.afterEachFrame { _ in
            if await worker.rendered.count == 1 { try? await engine.rerender(job, FrameSet([3])) }
        }
        next.withLock { $0 = worker }
        try await engine.rerender(job, FrameSet([3, 5]))
        _ = try await ended(job, .finished)
        #expect(await worker.rendered == [3, 3, 5])
    }

    @Test("A frame that failed before makes no room for itself where somebody else has a file")
    func notOurs() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...3, failed: [4], .failed)
        try Data("from another job".utf8).write(to: output.appending(path: "4.png"))
        try await engine.rerender(job, FrameSet([4]))
        try await waitUntil("it asks") { try store.job(job)?.state == .paused }
        #expect(text(4) == "from another job")
        #expect(try store.job(job)?.reason?.contains("--replace") == true)
    }

    @Test("The setting for flagged frames reaches no job that had ended before, also after a re-render")
    func oldJobs() async throws {
        defer { remove() }
        var settings = Settings()
        settings.rerendersFlagged = true
        let engine = try engine(settings)
        let old = try await job(engine, done: 1...6, .finished)
        try await engine.rerender(old, FrameSet([2]))
        #expect(try await ended(old, .finished).findings.sendsBack == nil)
        try FileManager.default.removeItem(at: output)
        let new = try await engine.add(request())
        #expect(try await ended(new.id, .finished).findings.sendsBack == true)
    }

    @Test("What an earlier run left in the way doesn't hold up a chosen frame")
    func inTheWay() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...2, .cancelled)
        try Data("from somebody else".utf8).write(to: output.appending(path: "3.png"))
        let placer = FramePlacer(output: output)
        let name = JobRun.stagingName(store, job, 3)
        try tinyPNG.write(to: try placer.makeStagingFolder(for: name).appending(path: "3.png"))
        try store.record(
            FrameRecord(
                job: job, frame: 3, state: .placing, files: ["3.png"], attempts: 1,
                digest: try placer.digest(name),
                at: Date()))
        try await engine.rerender(job, FrameSet([1]))
        _ = try await ended(job, .cancelled)
        #expect(await rendered() == [1] && text(3) == "from somebody else")
    }

    @Test("A move that was stopped halfway is finished later, and the record says what is there then")
    func halfMoved() async throws {
        defer {
            chmod(output.path, 0o755)
            remove()
        }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        // Bullpen's own folder is there already, and then nothing can be changed beside it any more.
        try FileManager.default.createDirectory(
            at: output.appending(path: ".bullpen"), withIntermediateDirectories: true)
        let worker = PretendWorker(frames: "1-6")
        await worker.afterEachFrame { [output] _ in chmod(output.path, 0o555) }
        next.withLock { $0 = worker }
        try await engine.rerender(job, FrameSet([3]))
        try await waitUntil("the move doesn't work") {
            try await !worker.rendered.isEmpty && store.job(job)?.state == .waiting
        }
        try await engine.cancel(job)
        #expect(try done(job) == [1, 2, 3, 4, 5, 6])
        chmod(output.path, 0o755)
        try await engine.rerender(job, FrameSet([1]))
        _ = try await ended(job, .finished)
        #expect(await rendered() == [1])
        for frame in try store.frames(of: job) {
            #expect(try FrameDigest.of(frame.files, in: output) == frame.digest, "frame \(frame.frame)")
        }
    }

    @Test(
        "A move that a locked file stops is remembered until the file is free, also after it was tried again",
        arguments: [false, true])
    func lockedFile(_ isTriedAgain: Bool) async throws {
        let file = output.appending(path: "3.png").path
        defer {
            chflags(file, 0)
            remove()
        }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        chflags(file, UInt32(UF_IMMUTABLE))
        let worker = PretendWorker(frames: "1-6")
        next.withLock { $0 = worker }
        try await engine.rerender(job, FrameSet([3]))
        try await waitUntil("the move doesn't work") {
            try await !worker.rendered.isEmpty && [.waiting, .paused].contains(store.job(job)?.state)
        }
        if isTriedAgain {
            let before = workers.withLock { $0.count }
            try await engine.resume(job)
            try await waitUntil("it was tried again") {
                try workers.withLock { $0.count } > before
                    && [.waiting, .paused].contains(store.job(job)?.state)
            }
        }
        try await engine.cancel(job)
        try await engine.rerender(job, FrameSet([1]))
        try await waitUntil("frame 1 is there") {
            try [.finished, .waiting, .paused].contains(store.job(job)?.state) && text(1) == nil
        }
        chflags(file, 0)
        try await engine.cancel(job)
        try await engine.rerender(job, FrameSet([2]))
        _ = try await ended(job, .finished)
        for frame in try store.frames(of: job) {
            #expect(try FrameDigest.of(frame.files, in: output) == frame.digest, "frame \(frame.frame)")
        }
        #expect(try done(job) == [1, 2, 3, 4, 5, 6])
    }

    @Test("A frame that waits for its place isn't thrown away for a new version, whatever else is asked for")
    func waiting() async throws {
        defer { remove() }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: output.appending(path: "2.png"))
        let engine = try engine()
        let id = try await engine.add(try request()).id
        try await waitUntil("it asks") { try store.job(id)?.state == .paused }
        #expect(try done(id) == [1, 3, 4, 5, 6])
        let refusal = await #expect(throws: Problem.self) { try await engine.rerender(id, FrameSet([2, 5])) }
        #expect(refusal?.message.hasPrefix("Frame 2 of shot is rendered and waits, because files") == true)
        try await engine.rerender(id, FrameSet([5]))
        try await engine.resume(id, replacing: true)
        _ = try await ended(id, .finished)
        var all: [Int] = []
        for worker in workers.withLock({ $0 }) { all += await worker.rendered }
        #expect(all.filter { $0 == 2 }.count == 1 && all.filter { $0 == 5 }.count == 2, "\(all)")
        // Whatever left it behind, resuming a finished job would do nothing about it.
        try store.change(id) { $0.findings.inTheWay = FrameSet([3]) }
        try await engine.rerender(id, FrameSet([3]))
        _ = try await ended(id, .finished)
    }

    @Test("Cancelled while a new version waits for its place, the job still has every frame")
    func cancelledInBetween() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        let old = try #require(try store.finished(FrameSet([3]), of: job, limit: 1).first)
        try store.change(job) {
            $0.findings.again = .init(
                frames: FrameSet([3]), earlier: [3: old], before: .init(state: .finished))
            ($0.state, $0.placement) = (.waiting, .byHand(.hold))
        }
        var placing = old
        (placing.state, placing.digest) = (.placing, "the new one")
        try store.record(placing)
        try await engine.cancel(job)
        #expect(try done(job) == [1, 2, 3, 4, 5, 6])
        #expect(try store.finished(FrameSet([3]), of: job, limit: 1) == [old])
    }

    @Test("Chosen frames of a job whose rest runs in the background don't wait for a free Mac")
    func background() async throws {
        defer { remove() }
        let engine = try engine()
        let id = try await job(engine, done: 1...3, .cancelled)
        try store.change(id) {
            ($0.request.restInBackground, $0.request.firstFrames) = (true, FrameSet([1]))
            $0.state = .waiting
        }
        var job = try #require(try store.job(id))
        #expect(await engine.isAtRest(job))
        // Rendered, and somebody has to decide about the file in its place. The rest doesn't wait for that in front.
        try store.record(
            FrameRecord(job: id, frame: 1, state: .placing, files: ["1.png"], attempts: 1, at: Date()))
        #expect(await !engine.isAtRest(job))
        job.findings.inTheWay = FrameSet([1])
        #expect(await engine.isAtRest(job))
        job.findings.again = .init(frames: FrameSet([2]))
        #expect(await !engine.isAtRest(job))
    }

    @Test("In a job whose last frames failed, a chosen one renders, and the job says what it said before")
    func failedJob() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...3, failed: [4, 5, 6], .failed)
        try await engine.rerender(job, FrameSet([1]))
        let after = try await ended(job, .failed)
        #expect(await rendered() == [1])
        #expect(after.reason?.contains("4-6 failed") == true)
        #expect(try store.frames(of: job, .failed) == FrameSet([4, 5, 6]))
        let bad = PretendWorker(frames: "1-6")
        await bad.always(4, .crash)
        next.withLock { $0 = bad }
        try await engine.rerender(job, FrameSet([4]))
        #expect(try await ended(job, .failed).reason == "Frame 4 failed", "nothing is there")
        try store.change(job) { $0.request.frames = FrameSet(1...8) }
        try await engine.rerender(job, FrameSet([4, 5, 6]))
        #expect(try await ended(job, .failed).reason == "2 frames of this job aren't rendered yet")
        try store.change(job) { $0.request.frames = FrameSet(1...6) }
        // With the failed ones as well, everything is there.
        try await engine.rerender(job, FrameSet([4, 5, 6]))
        _ = try await ended(job, .finished)
        #expect(await rendered() == [4, 5, 6])
    }

    @Test(
        "A new version that fails changes nothing, and the job says so",
        arguments: [PretendWorker.Behavior.save(Data("half a pic".utf8)), .saveNothing, .crash])
    func failing(_ behavior: PretendWorker.Behavior) async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        let before = try store.finished(FrameSet([3]), of: job, limit: 1)
        let bad = PretendWorker(frames: "1-6")
        await bad.always(3, behavior)
        next.withLock { $0 = bad }
        try await engine.rerender(job, FrameSet([3]))
        let after = try await ended(job, .failed)
        #expect(after.reason == "Frame 3 failed. The previous version is kept")
        #expect(text(3) == "version 1 of 3")
        #expect(try store.finished(FrameSet([3]), of: job, limit: 1) == before)
        // Resume tries it again, and only this one.
        try await engine.resume(job)
        _ = try await ended(job, .finished)
        #expect(await rendered() == [3])
        #expect(text(3) == nil && text(2) == "version 1 of 2")
    }

    @Test("When no chosen frame works, it stops after a few")
    func hopeless() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        let bad = PretendWorker(frames: "1-6")
        for frame in 1...6 { await bad.always(frame, .crash) }
        next.withLock { $0 = bad }
        try await engine.rerender(job, FrameSet(1...6))
        let after = try await ended(job, .failed)
        #expect(after.reason?.hasPrefix("The last 3 frames all failed") == true)
        #expect(Set(await rendered()) == [1, 2, 3])
        #expect(try done(job) == [1, 2, 3, 4, 5, 6])
    }

    @Test("A crash while a new version gets into its place costs neither version")
    func crash() async throws {
        defer { remove() }
        let engine = try engine()
        let job = try await job(engine, done: 1...6, .finished)
        let old = try store.finished(FrameSet([2, 3]), of: job, limit: 2)
        func chosen(_ frames: [Int]) throws {
            try store.change(job) {
                var again = JobRecord.Again()
                (again.frames, again.before) = (FrameSet(frames), .init(state: .finished))
                again.earlier = Dictionary(uniqueKeysWithValues: old.map { ($0.frame, $0) })
                (again.askedAt, $0.state) = (Date(timeIntervalSinceNow: -60), .waiting)
                $0.findings.again = again
            }
        }
        func placing(_ frame: Int, _ digest: String) throws {
            try store.record(
                FrameRecord(
                    job: job, frame: frame, state: .placing, files: ["\(frame).png"], attempts: 1,
                    digest: digest, at: Date()))
        }
        // Frame 2 is moved and not on record yet. What was staged for frame 3 is lost.
        try chosen([2, 3])
        try tinyPNG.write(to: output.appending(path: "2.png"))
        try placing(2, FrameDigest.of(["2.png"], in: output))
        try placing(3, "something else")
        let bad = PretendWorker(frames: "1-6")
        await bad.always(3, .crash)
        let run = JobRun(job, store: store, worker: bad, rules: fast)
        #expect(
            await run.run { false } == .failed("Frame 3 failed. The previous version is kept"))
        #expect(Set(await bad.rendered) == [3], "frame 2 is there")
        #expect(text(2) == nil && text(3) == "version 1 of 3")
        #expect(try done(job) == [1, 2, 3, 4, 5, 6])
        #expect(try store.finished(FrameSet([3]), of: job, limit: 1) == [old[1]])
        _ = engine
    }
    private var fast: JobRun.Rules {
        var rules = JobRun.Rules()
        rules.pauseBeforeRetry = .zero
        return rules
    }

    @Test("A new version that the program finished alone is used, and one from before the question isn't")
    func finishedAlone() async throws {
        defer { remove() }
        let engine = try engine()
        for (asked, expected) in [(-60.0, [Int]()), (60, [2])] {
            let job = try await job(engine, done: 1...6, .finished)
            try store.change(job) {
                var again = JobRecord.Again()
                (again.frames, again.before) = (FrameSet([2]), .init(state: .finished))
                (again.askedAt, $0.state) = (Date(timeIntervalSinceNow: asked), .waiting)
                $0.findings.again = again
            }
            let staging = output.appending(path: ".bullpen/staging/\(store.id)-job\(job)-2")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try tinyPNG.write(to: staging.appending(path: "2.png"))
            try Data().write(to: staging.appending(path: FramePlacer.finishedMark))
            let worker = PretendWorker(frames: "1-6")
            #expect(await JobRun(job, store: store, worker: worker, rules: fast).run { false } == .finished)
            #expect(await worker.rendered == expected)
            #expect(text(2) == nil)
        }
    }

    @Test(
        "While the job still renders, chosen frames come again with the repaired scene, and the rest goes on")
    func whileRendering() async throws {
        defer { remove() }
        let engine = try engine()
        let scene = home.appending(path: "shot.blend")
        try Data("wrong".utf8).write(to: scene)
        let worker = PretendWorker(frames: "1-6", files: [scene.path])
        let id = Shared<JobID?>(nil)
        await worker.afterEachFrame { frame in
            guard frame == 3, let job = id.withLock({ $0 }), await worker.opened == 1 else { return }
            try? Data("repaired".utf8).write(to: scene)
            try? await engine.rerender(job, FrameSet([1]))
        }
        next.withLock { $0 = worker }
        let job = try await engine.add(request(), placement: .byHand(.hold))
        id.withLock { $0 = job.id }
        try await engine.resume(job.id)
        _ = try await ended(job.id, .finished)
        #expect(await worker.rendered == [1, 2, 3, 1, 4, 5, 6])
        #expect(await worker.opened == 2, "the program had the old scene in memory")
    }

    @Test("A question that comes while a job ends is answered, whichever way it ends")
    func whileEnding() async throws {
        defer { remove() }
        for (outcome, state) in [
            (JobRun.Outcome.finished, JobRecord.State.finished), (.failed("It crashed"), .failed),
        ] {
            var job = try store.add(request(), at: Date())
            job.state = .rendering
            job.findings.again = .init(frames: FrameSet([1, 3]), new: FrameSet([1, 3]))
            Engine.end(&job, with: outcome, at: Date())
            #expect(job.state == .waiting && job.findings.again?.before?.state == state)
            job.state = .rendering
            #expect(job.findings.again?.new == nil)
            Engine.end(&job, with: .asBefore, at: Date())
            #expect(job.state == state && job.findings.again == nil)
            #expect(job.reason == (state == .failed ? "It crashed" : nil))
        }
        // A test frame renders once more before anybody approves it. Pause and stop still mean what they say.
        for (state, outcome, expected) in [
            (JobRecord.State.rendering, JobRun.Outcome.needsApproval, JobRecord.State.waiting),
            (.paused, .finished, .paused), (.stopping, .finished, .finished),
            (.stopping, .paused, .cancelled),
        ] {
            var job = try store.add(request(), at: Date())
            (job.state, job.findings.again) = (state, .init(frames: FrameSet([1]), new: FrameSet([1])))
            Engine.end(&job, with: outcome, at: Date())
            #expect(job.state == expected, "\(state) \(outcome)")
        }
    }
}
