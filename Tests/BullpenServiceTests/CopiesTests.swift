import BullpenCore
import BullpenFrames
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

@Suite("Copying finished frames")
final class CopiesTests {
    private let root = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private let store: Store
    private let time = Shared(Date(timeIntervalSince1970: 1_800_000_000))
    private var frames: URL { root.appending(path: "frames") }
    private var target: URL { root.appending(path: "copies") }

    init() throws {
        try FileManager.default.createDirectory(
            at: root.appending(path: "frames"), withIntermediateDirectories: true)
        store = try Store(folder: root.appending(path: "home"))
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func copies() -> Copies {
        Copies(store: store, patience: .seconds(60)) { [time] in time.withLock { $0 } }
    }
    private func job(copyTo: String?, folder: URL? = nil) throws -> JobID {
        var request = JobRecord.Request(
            name: "shot", command: ["x"], directory: "/", environment: [:], sender: Sender(name: "You"),
            folder: (folder ?? frames).path, frames: FrameSet(1...30), workload: .cpu, waitsFor: [],
            allowPauses: true)
        request.copyTo = copyTo
        return try store.add(request, at: time.withLock { $0 }).id
    }
    private func finish(_ frame: Int, of job: JobID, _ text: String) throws {
        try Data(text.utf8).write(to: frames.appending(path: "\(frame).png"))
        try store.record(
            FrameRecord(
                job: job, frame: frame, state: .done, files: ["\(frame).png"], attempts: 1,
                digest: try FrameDigest.of(["\(frame).png"], in: frames), bytes: Int64(text.utf8.count),
                at: time.withLock { $0 }))
    }
    private func there() -> [String: String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: target.path)) ?? []
        return Dictionary(
            uniqueKeysWithValues: names.map {
                ($0, (try? String(contentsOf: target.appending(path: $0), encoding: .utf8)) ?? "")
            })
    }

    @Test("Every finished frame is copied once, also after a restart and after the job has ended")
    func copy() async throws {
        let (job, other) = (try job(copyTo: target.path), try job(copyTo: nil))
        for frame in 1...25 { try finish(frame, of: job, "frame \(frame)") }
        try finish(26, of: other, "not asked for")
        #expect(try store.copiesLeft(of: job) == 25)
        #expect(await copies().copyDue(), "there are more than it takes at once")
        #expect(try store.copiesLeft(of: job) == 5)
        try store.change(job) { $0.state = .finished }
        // Another service goes on where this one was.
        #expect(await copies().copyDue() == false)
        #expect(there().count == 25 && there()["7.png"] == "frame 7")
        #expect(try store.jobsToCopy().isEmpty && store.copiesLeft(of: job) == 0)
    }

    @Test("A frame that is rendered again replaces its copy")
    func again() async throws {
        let job = try job(copyTo: target.path)
        try finish(1, of: job, "first")
        await copies().copyDue()
        // Between the two, the frame isn't there at all.
        try store.forget([1], of: job)
        await copies().copyDue()
        #expect(there() == ["1.png": "first"])
        try finish(1, of: job, "second")
        #expect(try store.copiesLeft(of: job) == 1)
        await copies().copyDue()
        #expect(there() == ["1.png": "second"])
        #expect(try store.copiesLeft(of: job) == 0)
    }

    @Test("What stops the copies is said once, and tried again after a while")
    func problem() async throws {
        let job = try job(copyTo: target.path)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: target.appending(path: "1.png"))
        try finish(1, of: job, "frame")
        let copies = copies()
        for _ in 0..<3 {
            await copies.copyDue()
            time.withLock { $0 += 61 }
        }
        let words = "Another file named 1.png is in the folder for copies already"
        #expect(await copies.problem(of: job) == words)
        #expect(there() == ["1.png": "mine"])
        // Another service says it no second time.
        let next = self.copies()
        await next.copyDue()
        #expect(try store.events(of: job).map(\.text) == ["Frame 1 isn't copied yet. \(words)"])
        try FileManager.default.removeItem(at: target.appending(path: "1.png"))
        time.withLock { $0 += 301 }
        await copies.copyDue()
        #expect(there() == ["1.png": "frame"])
        #expect(await copies.problem(of: job) == nil)
        #expect(try store.events(of: job).last?.text == "Frames are copied again")
    }

    @Test("One frame that can't be copied holds up no other one")
    func oneBad() async throws {
        let job = try job(copyTo: target.path)
        for frame in 1...10 { try finish(frame, of: job, "frame \(frame)") }
        try Data("painted over".utf8).write(to: frames.appending(path: "2.png"))
        try FileManager.default.removeItem(at: frames.appending(path: "5.png"))
        let copies = copies()
        await copies.copyDue()
        await copies.copyDue()
        #expect(there().count == 8 && there()["2.png"] == nil)
        #expect(
            await copies.problem(of: job) == "2.png has changed since it was rendered, so it wasn't copied")
        #expect(try store.copiesLeft(of: job) == 2)
    }

    @Test("A later job that may replace the frames replaces their copies, too")
    func laterJob() async throws {
        let first = try job(copyTo: target.path)
        try finish(1, of: first, "first")
        await copies().copyDue()
        let second = try job(copyTo: target.path)
        try store.change(second) { $0.request.replaces = true }
        try finish(1, of: second, "second")
        await copies().copyDue()
        #expect(there() == ["1.png": "second"])
        #expect(try store.copiesLeft(of: second) == 0)
    }

    @Test("A copy of an earlier job stays unless the new job may replace files")
    func lastCopy() async throws {
        let first = try job(copyTo: target.path)
        try finish(1, of: first, "shot A")
        await copies().copyDue()
        try FileManager.default.removeItem(at: frames.appending(path: "1.png"))
        let second = try job(copyTo: target.path)
        try finish(1, of: second, "shot B")
        let copies = copies()
        await copies.copyDue()
        #expect(there() == ["1.png": "shot A"])
        #expect(await copies.problem(of: second)?.contains("Another file named 1.png") == true)
    }

    @Test("A problem that is solved while no service runs ends in the log too, so the next one is said")
    func solvedMeanwhile() async throws {
        let job = try job(copyTo: target.path)
        try finish(1, of: job, "frame")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: target.appending(path: "1.png"))
        await copies().copyDue()
        try FileManager.default.removeItem(at: target.appending(path: "1.png"))
        // Another one that doesn't work yet comes after a good one, so it isn't over.
        try finish(5, of: job, "frame")
        try Data("painted over".utf8).write(to: frames.appending(path: "5.png"))
        await copies().copyDue()
        #expect(there()["1.png"] == "frame")
        #expect(try store.events(of: job).map(\.text).filter { $0 == "Frames are copied again" }.isEmpty)
        try finish(5, of: job, "frame")
        let next = copies()
        await next.copyDue()
        #expect(try store.events(of: job).map(\.text).last == "Frames are copied again")
        try Data("mine".utf8).write(to: target.appending(path: "2.png"))
        try finish(2, of: job, "frame")
        await next.copyDue()
        #expect(try store.events(of: job).last?.text.hasPrefix("Frame 2 isn't copied yet") == true)
    }

    @Test("Two shots with the same folder for copies never replace each other's")
    func sharedFolder() async throws {
        let first = try job(copyTo: target.path)
        try finish(1, of: first, "shot A")
        await copies().copyDue()
        let other = root.appending(path: "other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let second = try job(copyTo: target.path, folder: other)
        try Data("shot B".utf8).write(to: other.appending(path: "1.png"))
        try store.record(
            FrameRecord(
                job: second, frame: 1, state: .done, files: ["1.png"], attempts: 1,
                digest: try FrameDigest.of(["1.png"], in: other), at: time.withLock { $0 }))
        let copies = copies()
        await copies.copyDue()
        #expect(there() == ["1.png": "shot A"])
        #expect(
            await copies.problem(of: second) == "Another file named 1.png is in the folder for copies already"
        )
    }

    @Test("Many frames with a problem are one line in the log, also over hours and without the folder")
    func oneLine() async throws {
        let job = try job(copyTo: target.path)
        for frame in 1...30 { try finish(frame, of: job, "frame \(frame)") }
        try FileManager.default.moveItem(at: frames, to: root.appending(path: "away"))
        let copies = copies()
        for _ in 0..<12 {
            await copies.copyDue()
            time.withLock { $0 += 301 }
        }
        #expect(await copies.problem(of: job) == "The output folder frames isn't there")
        #expect(
            try store.events(of: job).map(\.text) == [
                "Frame 1 isn't copied yet. The output folder frames isn't there"
            ])
        try FileManager.default.moveItem(at: root.appending(path: "away"), to: frames)
        for frame in [3, 9] { try Data("mine".utf8).write(to: frames.appending(path: "\(frame).png")) }
        for _ in 0..<12 {
            await copies.copyDue()
            time.withLock { $0 += 301 }
        }
        #expect(there().count == 28)
        #expect(try store.events(of: job).count <= 3)
    }

    @Test("A locked frame is copied, and the copy isn't locked")
    func locked() async throws {
        let job = try job(copyTo: target.path)
        try finish(1, of: job, "frame")
        try FileManager.default.setAttributes(
            [.immutable: true], ofItemAtPath: frames.appending(path: "1.png").path)
        defer {
            try? FileManager.default.setAttributes(
                [.immutable: false], ofItemAtPath: frames.appending(path: "1.png").path)
        }
        await copies().copyDue()
        #expect(there() == ["1.png": "frame"])
        try Data("mine".utf8).write(to: target.appending(path: "1.png"))
    }

    @Test("Without the drive, nothing is made in its place")
    func drive() async throws {
        let job = try job(copyTo: "/Volumes/No such drive \(UUID().uuidString)/copies")
        try finish(1, of: job, "frame")
        let copies = copies()
        await copies.copyDue()
        #expect(await copies.problem(of: job)?.hasSuffix("isn't connected") == true)
    }

    /// A job with two finished frames, no copies, and a command that leaves a mark each time it runs.
    private func jobWithCommand(endedAs state: JobRecord.State) throws -> JobID {
        let job = try job(copyTo: target.path)
        try store.change(job) {
            $0.startedAt = self.time.withLock { $0 }
            $0.request.afterwards = ["/bin/sh", "-c", "printf x >> '\(mark.path)'"]
        }
        for frame in 1...2 { try finish(frame, of: job, "frame") }
        try end(job, as: state)
        return job
    }
    private func end(_ job: JobID, as state: JobRecord.State) throws {
        try store.change(job) { ($0.state, $0.endedAt) = (state, self.time.withLock { $0 }) }
    }
    private var mark: URL { root.appending(path: "ran.txt") }
    private var runs: Int { (try? String(contentsOf: mark, encoding: .utf8).count) ?? 0 }
    private func afterwards() throws -> Afterwards {
        let mac = PretendMac()
        mac.state.withLock { $0.hold = .queuePaused }
        let engine = try Engine(store: store, mac: mac) { _ in throw NeverHappened(what: "a job started") }
        let home = BullpenHome(environment: ["BULLPEN_HOME": root.appending(path: "home").path])
        return Afterwards(
            store: store, workshop: try Workshop(home: home, store: store, environment: [:]),
            clock: { [time] in time.withLock { $0 } }, isOver: { await engine.isOver($0) })
    }
    private func copyOne(_ frame: Int, of job: JobID) throws {
        let digest = try #require(try store.frames(of: job).first { $0.frame == frame }?.digest)
        try store.record(copy: .init(digest: digest, files: [:]), of: frame, job: job)
    }
    private func look(_ times: Int, _ afterwards: Afterwards) async {
        for _ in 0..<times { await pass(0.001, afterwards) }
    }
    private func pass(_ seconds: Double, _ afterwards: Afterwards) async {
        time.withLock { $0 += seconds }
        await afterwards.runDue()
        await afterwards.wait()
    }

    @Test(
        "The command for the end waits a week for the copies, and then doesn't run",
        arguments: [JobRecord.State.finished, .failed, .cancelled])
    func commandWithoutCopies(state: JobRecord.State) async throws {
        let (job, afterwards) = (try jobWithCommand(endedAs: state), try afterwards())
        func said(_ text: String) throws -> Int {
            try store.events(of: job).filter { $0.text.contains(text) }.count
        }
        let limit = Reading.day(
            time.withLock { $0 + Afterwards.patience }, now: time.withLock { $0 })
        await pass(61, afterwards)
        await pass(Afterwards.patience - 61, afterwards)
        #expect(try said("waits for the copies of 2 frames, at least until \(limit)") == 1)
        await look(Afterwards.lastLooks - 1, afterwards)
        #expect(try store.job(job)?.findings.isCommandDue == true)
        await look(2, afterwards)
        #expect(try store.job(job)?.findings.isCommandDue == nil)
        #expect(try said("didn't run, because 2 frames still have no copy after 7 days") == 1)
        // The copies are still made, and the command doesn't come back with them.
        #expect(try store.jobsToCopy() == [job])
        await copies().copyDue()
        #expect(there().count == 2)
        await pass(1, afterwards)
        #expect(runs == 0)
        // Resumed, the job ends anew, and so does its wait.
        try store.change(job) { ($0.state, $0.endedAt) = (.waiting, nil) }
        try finish(3, of: job, "frame")
        try end(job, as: state)
        await pass(Afterwards.patience - 1, afterwards)
        #expect(runs == 0)
        await copies().copyDue()
        await pass(2, afterwards)
        #expect(runs == 1)
    }

    @Test("After a week with the Mac off, the copies get their try before the command is given up")
    func commandAfterAWeekOff() async throws {
        let (job, afterwards) = (try jobWithCommand(endedAs: .finished), try afterwards())
        await pass(Afterwards.patience * 2, afterwards)
        #expect(try store.job(job)?.findings.isCommandDue == true && runs == 0)
        // The Mac wakes up for a moment, and sleeps on.
        await pass(86400, afterwards)
        #expect(try store.job(job)?.findings.isCommandDue == true)
        await copies().copyDue()
        await pass(2, afterwards)
        #expect(runs == 1)
    }

    @Test("The command isn't given up while copies are still being made")
    func commandWhileCopying() async throws {
        let (job, afterwards) = (try jobWithCommand(endedAs: .finished), try afterwards())
        await pass(Afterwards.patience, afterwards)
        await look(Afterwards.lastLooks - 1, afterwards)
        try copyOne(1, of: job)
        await look(Afterwards.lastLooks - 1, afterwards)
        #expect(try store.copiesLeft(of: job) == 1 && store.job(job)?.findings.isCommandDue == true)
        await copies().copyDue()
        await pass(2, afterwards)
        #expect(runs == 1)
    }
}
