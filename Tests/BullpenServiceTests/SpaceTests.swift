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

    private func space() -> Space {
        var space = Space(store: store)
        space.moveToTrash = { [trash] in
            try FileManager.default.moveItem(
                at: $0, to: trash.appending(path: "\(UUID().uuidString)-\($0.lastPathComponent)"))
        }
        return space
    }
    private func job(_ count: Int, state: JobRecord.State = .finished) throws -> JobRecord {
        let request = JobRecord.Request(
            name: "shot", command: ["x"], directory: "/", environment: [:], sender: Sender(name: "You"),
            folder: frames.path, frames: FrameSet(1...30), workload: .gpu, waitsFor: [], allowPauses: true)
        let job = try store.add(request, at: Date())
        for frame in 1...count {
            try Data("frame \(frame)".utf8).write(to: frames.appending(path: "\(frame).png"))
            try store.record(
                FrameRecord(
                    job: job.id, frame: frame, state: .done, files: ["\(frame).png"], seconds: 5, attempts: 1,
                    bytes: 7, at: Date()))
        }
        try store.change(job.id) { ($0.state, $0.endedAt) = (state, state.hasEnded ? Date() : nil) }
        return try #require(try store.job(job.id))
    }
    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: frames.path).filter { !$0.hasPrefix(".") }
            .sorted()
    }

    @Test("Only this job's own, unchanged frames go to the Trash, and the job stays in the history")
    func trashing() async throws {
        let job = try job(5)
        try Data("not a frame".utf8).write(to: frames.appending(path: "notes.txt"))
        try Data("painted".utf8).write(to: frames.appending(path: "2.png"))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(60)],
            ofItemAtPath: frames.appending(path: "2.png").path)
        try Data("frame 3, and more".utf8).write(to: frames.appending(path: "3.png"))
        let done = try await space().trash(job, onlyReplaced: false)
        #expect(done == .init(frames: 3, bytes: 21, framesKept: 2))
        #expect(try names() == ["2.png", "3.png", "notes.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: trash.path).count == 3)
        #expect(try store.job(job.id)?.state == .finished && store.frames(of: job.id).count == 5)
        let left = try await space().list(free: { _ in nil }, keep: 0)
        #expect(left.jobs.map(\.frames) == [2])
        #expect(try store.events(of: job.id).last?.text == "3 frames moved to the Trash, 21 bytes")
        // Once more finds nothing new.
        #expect(try await space().trash(job, onlyReplaced: false).frames == 0)
    }

    @Test("A job that goes on keeps its frames, and so does one with copies to come")
    func refused() async throws {
        let going = try job(2, state: .rendering)
        await #expect(throws: Problem.self) { try await self.space().trash(going, onlyReplaced: false) }
        let copying = try job(2)
        try store.change(copying.id) { $0.request.copyTo = "/Volumes/Second/shot" }
        await #expect(throws: Problem.self) {
            try await self.space().trash(try #require(self.store.job(copying.id)), onlyReplaced: false)
        }
        #expect(try names() == ["1.png", "2.png"])
    }

    @Test("Replaced versions count, and go alone if somebody wants that")
    func replaced() async throws {
        let job = try job(2)
        // The way a frame that renders again gets into its place.
        let placer = FramePlacer(output: frames)
        let name = JobRun.stagingName(store, job.id, 1)
        let staging = try placer.makeStagingFolder(for: name)
        try Data("a new version".utf8).write(to: staging.appending(path: "1.png.txt"))
        try Data("old".utf8).write(to: frames.appending(path: "1.png.txt"))
        _ = try placer.place(name, replacing: true, now: Date())
        let before = try await space().list(free: { _ in 1000 }, keep: 300)
        #expect(before.jobs.first?.replacedBytes == 3 && before.jobs.first?.bytes == 14)
        #expect(before.framesThatFit == 100 && before.freeBytes == 1000)
        let done = try await space().trash(job, onlyReplaced: true)
        #expect(done == .init(frames: 0, bytes: 3, framesKept: 0))
        #expect(try names() == ["1.png", "1.png.txt", "2.png"])
        #expect(try await space().list(free: { _ in nil }, keep: 0).jobs.first?.replacedBytes == nil)
    }
}
