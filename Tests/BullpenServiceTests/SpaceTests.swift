import BullpenCore
import BullpenFrames
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

@Suite("Room for frames")
final class SpaceTests {
    private let root = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private let store: Store
    private var frames: URL { root.appending(path: "frames") }
    private var trash: URL { root.appending(path: "trash") }

    init() throws {
        for name in ["frames", "trash"] {
            try FileManager.default.createDirectory(
                at: root.appending(path: name), withIntermediateDirectories: true)
        }
        store = try Store(folder: root.appending(path: "home"))
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    /// - Parameter refuses: The names of files that the Trash doesn't take.
    private func space(refuses: String...) -> Space {
        var space = Space(store: store)
        space.moveToTrash = { [trash] in
            guard !refuses.contains($0.lastPathComponent) else { throw CocoaError(.fileWriteNoPermission) }
            guard !refuses.contains("everything") else { throw CocoaError(.featureUnsupported) }
            let place = trash.appending(path: "\(UUID().uuidString)-\($0.lastPathComponent)")
            try FileManager.default.moveItem(at: $0, to: place)
            return place
        }
        return space
    }
    private func job(state: JobRecord.State = .finished) throws -> JobRecord {
        let request = JobRecord.Request(
            name: "shot", command: ["x"], directory: "/", environment: [:], sender: Sender(name: "You"),
            folder: frames.path, frames: FrameSet(1...30), workload: .gpu, waitsFor: [], allowPauses: true)
        let job = try store.add(request, at: Date())
        let volume = try OutputFolder.check(frames).volume
        try store.change(job.id) {
            ($0.state, $0.endedAt) = (state, state.hasEnded ? Date() : nil)
            ($0.findings.folder, $0.findings.volume) = (self.frames.path, volume)
        }
        return try #require(try store.job(job.id))
    }
    private func finish(_ frame: Int, of job: JobRecord, _ text: String? = nil, files: [String]? = nil) throws
    {
        let files = files ?? ["\(frame).png"]
        for file in files {
            try Data((text ?? "frame \(frame)").utf8).write(to: frames.appending(path: file))
        }
        try store.record(
            FrameRecord(
                job: job.id, frame: frame, state: .done, files: files, seconds: 5, attempts: 1,
                digest: try FrameDigest.of(files, in: frames), stamp: FrameStamp.of(files, in: frames),
                bytes: 7,
                at: Date()))
    }
    private func job(_ count: Int, state: JobRecord.State = .finished) throws -> JobRecord {
        let job = try job(state: state)
        for frame in 1...count { try finish(frame, of: job) }
        return job
    }
    private func names(_ folder: URL? = nil) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: (folder ?? frames).path)
            .filter { !$0.hasPrefix(".") }.sorted()
    }
    private func inTrash() throws -> [String] {
        try names(trash).map { try String(contentsOf: trash.appending(path: $0), encoding: .utf8) }.sorted()
    }
    /// The way a chosen frame renders again.
    private func render(_ frame: Int, of job: JobRecord, replacing: Bool = false) async throws {
        try store.change(job.id) {
            if !replacing {
                $0.findings.again = .init(frames: FrameSet([frame]), before: .init(state: .finished))
            }
            ($0.state, $0.request.replaces) = (.waiting, replacing)
            if replacing { $0.request.frames = FrameSet([frame]) }
        }
        let outcome = await JobRun(job.id, store: store, worker: PretendWorker(frames: "\(frame)")).run {
            false
        }
        #expect(outcome == (replacing ? .finished : .asBefore))
        try store.change(job.id) { ($0.state, $0.findings.again, $0.endedAt) = (.finished, nil, Date()) }
    }

    @Test("Only this job's own, unchanged frames go to the Trash, and the job stays in the history")
    func trashing() async throws {
        let job = try job(5)
        try Data("not a frame".utf8).write(to: frames.appending(path: "notes.txt"))
        // As large as it was, and older: only the contents say that it is another one.
        try Data("painted".utf8).write(to: frames.appending(path: "2.png"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 0)],
            ofItemAtPath: frames.appending(path: "2.png").path)
        var unknown = try #require(try store.frames(of: job.id).last)
        unknown.digest = nil
        try store.record(unknown)
        let done = try await space().trash(job, onlyReplaced: false)
        #expect(done == .init(frames: 3, bytes: 21, framesKept: 2))
        #expect(try names() == ["2.png", "5.png", "notes.txt"])
        #expect(try inTrash() == ["frame 1", "frame 3", "frame 4"])
        #expect(try store.job(job.id)?.state == .finished && store.frames(of: job.id).count == 5)
        let left = try await space().list(keep: 0)
        #expect(left.jobs.map(\.frames) == [2])
        #expect(try store.events(of: job.id).last?.text == "3 frames moved to the Trash, 21 bytes")
        // Once more finds nothing new, and what past frames took still says what new ones will.
        #expect(try await space().trash(job, onlyReplaced: false).frames == 0)
        #expect(try store.frameSummary(of: job.id).averageBytes == 7)
    }

    @Test("Jobs without a folder keep no other job out of the list")
    func withoutFolder() async throws {
        let job = try job(2)
        for _ in 1...2 {
            try store.add(
                .init(
                    name: "turn", command: ["x"], directory: "/", environment: [:],
                    sender: Sender(name: "You"),
                    workload: .cpu, waitsFor: [], allowPauses: true), at: Date())
        }
        #expect(try await space().list(keep: 0).jobs.map(\.job) == [job.id])
    }

    @Test("A job that goes on keeps its frames, and so do one with copies to come and one on another drive")
    func refused() async throws {
        let going = try job(2, state: .rendering)
        await #expect(throws: Problem.self) { try await self.space().trash(going, onlyReplaced: false) }
        let copying = try job(2)
        try store.change(copying.id) { $0.request.copyTo = "/Volumes/Second/shot" }
        await #expect(throws: Problem.self) {
            try await self.space().trash(try #require(self.store.job(copying.id)), onlyReplaced: false)
        }
        var another = try OutputFolder.check(frames).volume
        another.id = "another"
        try store.change(copying.id) { [another] in
            $0.request.copyTo = nil
            ($0.findings.folder, $0.findings.volume) = (self.frames.path, another)
        }
        await #expect(throws: Problem.self) {
            try await self.space().trash(try #require(self.store.job(copying.id)), onlyReplaced: false)
        }
        #expect(try names() == ["1.png", "2.png"])
    }

    @Test(
        "A frame goes to the Trash in whole or not at all, and what is there is on record whatever comes next"
    )
    func halfway() async throws {
        let job = try job()
        try finish(1, of: job)
        try finish(2, of: job, files: ["2.png", "2_depth.exr"])
        try finish(3, of: job)
        let done = try await space(refuses: "2_depth.exr").trash(job, onlyReplaced: false)
        #expect(done.frames == 2 && done.framesKept == 1 && done.reason != nil)
        #expect(try names() == ["2.png", "2_depth.exr"])
        #expect(try store.frames(of: job.id).map(\.files.isEmpty) == [true, false, true])
        #expect(try await space().list(keep: 0).jobs.map(\.frames) == [1])
        #expect(try await space().trash(job, onlyReplaced: false).frames == 1)
    }

    @Test("Of two jobs with the same folder, each file counts once, and the older one can't take it")
    func shared() async throws {
        let (first, second) = (try job(3), try job())
        // The very same picture again.
        try finish(3, of: second)
        try finish(4, of: second)
        let answer = try await space().list(keep: 300, free: 1000)
        #expect(
            Dictionary(uniqueKeysWithValues: answer.jobs.map { ($0.job, $0.frames) }) == [
                first.id: 2, second.id: 2,
            ])
        #expect(answer.jobs.reduce(0) { $0 + $1.bytes } == 28 && answer.framesThatFit == 100)
        #expect(answer.totalBytes ?? 0 > 1_000_000_000)
        let done = try await space().trash(first, onlyReplaced: false)
        #expect(done.frames == 2 && done.framesKept == 1)
        #expect(try names() == ["3.png", "4.png"])
    }

    @Test(
        "The same picture from a later job stays, by whatever way that one names the folder",
        arguments: ["link", "sub"])
    func otherPath(_ way: String) async throws {
        let first = try job(2)
        var request = first.request
        if way == "link" {
            let link = root.appending(path: "link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: frames)
            request.folder = link.path
        } else {
            request.folder = root.path
        }
        let second = try store.add(request, at: Date())
        try finish(2, of: first)
        var record = try #require(try store.frames(of: first.id).last)
        // Saved once more by the second job, with the same contents.
        try Data("frame 2".utf8).write(to: frames.appending(path: "2.png"))
        record.job = second.id
        record.files = [way == "sub" ? "frames/2.png" : "2.png"]
        record.stamp = FrameStamp.of(["2.png"], in: frames)
        try store.record(record)
        let done = try await space().trash(first, onlyReplaced: false)
        #expect(done.frames == 1 && done.framesKept == 1)
        #expect(try names() == ["2.png"])
    }

    @Test("Files that are gone already leave the record, also of the job that rendered them before")
    func gone() async throws {
        let (first, second) = (try job(3), try job(3))
        try FileManager.default.removeItem(at: frames.appending(path: "1.png"))
        let done = try await space().trash(second, onlyReplaced: false)
        #expect(done.frames == 2 && done.framesKept == 0)
        #expect(try await space().list(keep: 0).jobs.isEmpty)
        #expect(try store.frames(of: first.id).allSatisfy(\.files.isEmpty))
        #expect(try store.frameSummary(of: second.id).bytes == 0)
    }

    @Test(
        "A drive that goes away in the middle costs no record, of frames and of replaced versions",
        arguments: [true, false])
    func away(_ onlyReplaced: Bool) async throws {
        let job = try job(5)
        for frame in 1...3 { try await render(frame, of: job) }
        let (away, moved) = (root.appending(path: "away"), Shared(0))
        var space = space()
        let move = space.moveToTrash
        space.moveToTrash = { [frames] in
            let place = try move($0)
            moved.withLock { $0 += 1 }
            if moved.withLock({ $0 }) == 2 { try FileManager.default.moveItem(at: frames, to: away) }
            return place
        }
        await #expect(throws: Problem.self) { try await space.trash(job, onlyReplaced: onlyReplaced) }
        try FileManager.default.moveItem(at: away, to: frames)
        _ = try await self.space().trash(job, onlyReplaced: onlyReplaced)
        #expect(try ReplacedFrames.all(in: frames).isEmpty)
        #expect(try names().count == (onlyReplaced ? 5 : 0))
        #expect(try names(trash).count == (onlyReplaced ? 3 : 8))
    }

    @Test("Another folder at the same path costs no record, and neither does one that can't be opened")
    func anotherFolder() async throws {
        let job = try job(5)
        let (away, moved) = (root.appending(path: "away"), Shared(0))
        var space = space()
        let move = space.moveToTrash
        space.moveToTrash = { [frames] in
            let place = try move($0)
            moved.withLock { $0 += 1 }
            if moved.withLock({ $0 }) == 2 {
                try FileManager.default.moveItem(at: frames, to: away)
                try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
            }
            return place
        }
        await #expect(throws: Problem.self) { try await space.trash(job, onlyReplaced: false) }
        try FileManager.default.removeItem(at: frames)
        try FileManager.default.moveItem(at: away, to: frames)
        #expect(try store.frames(of: job.id).count { !$0.files.isEmpty } == 3)

        let deep = try self.job()
        try FileManager.default.createDirectory(
            at: frames.appending(path: "beauty"), withIntermediateDirectories: true)
        try finish(7, of: deep, files: ["beauty/7.png"])
        chmod(frames.appending(path: "beauty").path, 0)
        let done = try await self.space().trash(deep, onlyReplaced: false)
        chmod(frames.appending(path: "beauty").path, 0o755)
        #expect(done.framesKept == 1)
        #expect(try store.frames(of: deep.id).first?.files == ["beauty/7.png"])
    }

    @Test("A version that a later job rendered is listed too, once the first job renders the frame again")
    func threeTimes() async throws {
        let first = try job(3)
        let second = try job()
        try await render(3, of: second, replacing: true)
        try await render(3, of: first)
        let bytes = try await space().list(keep: 0).jobs.reduce(into: [:]) { $0[$1.job] = $1.replacedBytes }
        #expect(bytes[first.id] == 7 && bytes[second.id] == Int64(tinyPNG.count))
    }

    @Test("One file that can't be moved holds up no other one")
    func locked() async throws {
        let job = try job(6)
        let done = try await space(refuses: "1.png", "2.png", "3.png").trash(job, onlyReplaced: false)
        #expect(done.frames == 3 && done.framesKept == 3 && done.reason != nil)
        #expect(try names() == ["1.png", "2.png", "3.png"])
    }

    @Test("Where nothing can go to the Trash, it says so at once, and every file is still there")
    func noTrash() async throws {
        let job = try job(3)
        await #expect(throws: Problem.self) {
            try await self.space(refuses: "everything").trash(job, onlyReplaced: false)
        }
        #expect(try names() == ["1.png", "2.png", "3.png"])
        #expect(try await space().list(keep: 0).jobs.map(\.frames) == [3])
    }

    @Test("Replaced versions go alone if somebody wants that, and only the ones that this job rendered")
    func replaced() async throws {
        let first = try job(3)
        try await render(1, of: first)
        // Somebody painted over frame 2, and it renders again.
        try Data("painted".utf8).write(to: frames.appending(path: "2.png"))
        try await render(2, of: first)
        let list = try await space().list(keep: 0)
        #expect(list.jobs.first?.replacedBytes == 7)
        // Another job renders over all of it.
        let second = try job()
        try await render(3, of: second, replacing: true)
        #expect(try await space().trash(second, onlyReplaced: true).bytes == 0)
        #expect(try inTrash().isEmpty)
        #expect(try await space().list(keep: 0).jobs.first { $0.job == first.id }?.replacedBytes == 14)
        let done = try await space().trash(first, onlyReplaced: true)
        #expect(done == .init(frames: 0, bytes: 14, framesKept: 0))
        #expect(try inTrash() == ["frame 1", "frame 3"])
        #expect(try ReplacedFrames.all(in: frames).count == 1, "the painted one")
        #expect(try names() == ["1.png", "2.png", "3.png"])
        #expect(
            try await space().list(keep: 0).jobs.allSatisfy { $0.replacedBytes == nil })
    }

    @Test("A cancelled job that goes on renders what went to the Trash, and nothing starts in the middle")
    func afterwards() async throws {
        let workers = Shared([PretendWorker]())
        let engine = try Engine(store: store, mac: PretendMac()) { [store, workers] job in
            let worker = PretendWorker(frames: "1-3")
            workers.withLock { $0.append(worker) }
            return JobRun(job.id, store: store, worker: worker)
        }
        let job = try job(2, state: .cancelled)
        try store.change(job.id) { $0.request.frames = FrameSet(1...3) }
        try await engine.beginTrash(job.id)
        await #expect(throws: Problem.self) { try await engine.resume(job.id) }
        await #expect(throws: Problem.self) { try await engine.rerender(job.id, FrameSet([1])) }
        await #expect(throws: Problem.self) { try await engine.beginTrash(job.id) }
        _ = try await space().trash(job, onlyReplaced: false)
        await engine.endTrash(job.id)
        // A job that waits for this one may need its frames.
        var later = job.request
        later.waitsFor = [job.id]
        let waiting = try store.add(later, placement: .byHand(.hold), at: Date())
        await #expect(throws: Problem.self) { try await engine.beginTrash(job.id) }
        try store.change(waiting.id) { ($0.state, $0.endedAt) = (.cancelled, Date()) }
        // One that somebody wants again, and then the rest.
        try await engine.rerender(job.id, FrameSet([2]))
        try await waitUntil("it is cancelled again") {
            try store.job(job.id)?.state == .cancelled && names() == ["2.png"]
        }
        try await engine.resume(job.id)
        try await waitUntil("it is finished") { try store.job(job.id)?.state == .finished }
        #expect(try names() == ["1.png", "2.png", "3.png"])
        #expect(await workers.withLock { $0.last }?.rendered == [1, 3])
    }

    @Test("A finished job keeps its history, whatever renders again after its frames went to the Trash")
    func history() async throws {
        let engine = try Engine(store: store, mac: PretendMac()) { [store] job in
            JobRun(job.id, store: store, worker: PretendWorker(frames: "1-3"))
        }
        let job = try job(3)
        try store.change(job.id) { $0.request.frames = FrameSet(1...3) }
        _ = try await space().trash(job, onlyReplaced: false)
        try store.change(job.id) {
            ($0.state, $0.findings.again) = (
                .cancelled, .init(frames: FrameSet([2]), before: .init(state: .finished))
            )
        }
        try await engine.resume(job.id)
        try await waitUntil("it is finished") { try store.job(job.id)?.state == .finished }
        #expect(try store.frames(of: job.id).map(\.frame) == [1, 2, 3])
        #expect(try names() == ["2.png"])
    }

    @Test("Replaced versions go to the Trash after the days that the owner chose, and never without that")
    func keepDays() async throws {
        let time = Shared(Date())
        let clock: @Sendable () -> Date = { time.withLock { $0 } }
        let engine = try Engine(store: store, mac: PretendMac(), clock: clock) { _ in
            throw NeverHappened(what: "a job started")
        }
        let job = try job(2)
        try await render(1, of: job)
        time.withLock { $0 += 400 * 86400 }
        await engine.clearReplaced(space())
        #expect(try inTrash().isEmpty)
        try await engine.set("keep-replaced", to: "14d")
        await engine.clearReplaced(space())
        #expect(try inTrash() == ["frame 1"] && names() == ["1.png", "2.png"])
        // One that is newer stays.
        try await render(2, of: job)
        time.withLock { $0 = Date() + 13 * 86400 }
        await engine.clearReplaced(space())
        #expect(try inTrash().count == 1)
        await #expect(throws: (any Error).self) { try await engine.set("keep-replaced", to: "0d") }
    }

    @Test(
        "A move that was cut off is finished first, so nothing comes back after the frames went to the Trash")
    func cutOff() async throws {
        let engine = try Engine(store: store, mac: PretendMac()) { [store] job in
            JobRun(job.id, store: store, worker: PretendWorker(frames: "1-3"))
        }
        for goes in [true, false] {
            let job = try job(3)
            try store.change(job.id) { $0.request.frames = FrameSet(1...3) }
            let file = frames.appending(path: "3.png").path
            chflags(file, UInt32(UF_IMMUTABLE))
            defer { chflags(file, 0) }
            try await engine.rerender(job.id, FrameSet([3]))
            try await waitUntil("the move doesn't work") {
                try store.job(job.id)?.findings.again?.earlier != nil
                    && [.waiting, .paused].contains(store.job(job.id)?.state)
            }
            try await engine.cancel(job.id)
            chflags(file, 0)
            // Another job in the same folder finishes the move, or nobody has yet.
            if !goes { _ = try FramePlacer(output: frames).recover { _ in false } }
            let now = try #require(try store.job(job.id))
            // Nobody has seen the version before in the list yet.
            let before = try names(trash).count
            let few = try await space().trash(now, onlyReplaced: true)
            #expect(try few.bytes == 0 && names(trash).count == before)
            _ = try await space().trash(now, onlyReplaced: false)
            _ = try FramePlacer(output: frames).recover()
            #expect(try names().isEmpty)
            #expect(try ReplacedFrames.all(in: frames).isEmpty, "the version before went to the Trash, too")
            #expect(try store.replaced().isEmpty)
        }
    }

    @Test("Two drives at the same path have frames of their own")
    func twoDrives() async throws {
        for (drive, count) in [("one", 3), ("two", 2)] {
            let job = try job(count)
            try store.change(job.id) {
                $0.findings.folder = self.frames.path
                $0.findings.volume = .init(id: drive, name: "Renders", isNetwork: false, isRemovable: true)
            }
        }
        #expect(try store.space().map(\.frames).sorted() == [2, 3])
        #expect(try store.owner(of: ["1.png"], beside: JobID(2)) == nil)
    }
}
