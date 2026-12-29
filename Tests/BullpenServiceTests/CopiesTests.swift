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
}
