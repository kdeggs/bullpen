import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

@Suite("Storage")
struct StoreTests {
    private let folder = FileManager.default.temporaryDirectory.appending(
        path: "bullpen-\(UUID().uuidString)")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func request(_ name: String = "Opening shot") throws -> JobRecord.Request {
        JobRecord.Request(
            name: name, command: ["blender", "-b", "opening.blend", "-a"], directory: "/projects/one",
            environment: ["PATH": "/usr/bin"], sender: Sender(name: "Script", project: "/projects/one"),
            folder: "/projects/one/frames", frames: try FrameSet(parsing: "1-240"),
            testFrames: try FrameSet(parsing: "1,120"), workload: .gpu, waitsFor: [], allowPauses: true)
    }

    private func withStore(_ test: (Store) throws -> Void) throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try test(try Store(folder: folder))
    }

    @Test("A job comes back exactly as it was, after the service starts again")
    func survivesARestart() throws {
        try withStore { store in
            var job = try store.add(try request(), placement: .byHand(.after(JobID(3))), at: now)
            job = try #require(
                try store.change(job.id) {
                    $0.state = .needsApproval
                    $0.startedAt = now.addingTimeInterval(5)
                    $0.reason = "Test frames are ready"
                })
            let again = try Store(folder: folder)
            #expect(try again.job(job.id) == job)
            #expect(try again.queue() == [job])
        }
    }

    @Test("A job that was rendering goes back in line after a restart")
    func renderingAfterARestart() throws {
        try withStore { store in
            let job = try store.add(try request(), at: now)
            let rendering = try #require(try store.change(job.id) { $0.state = .rendering })
            #expect(rendering.afterRestart.state == .waiting)
            let paused = try #require(try store.change(job.id) { $0.state = .paused })
            #expect(paused.afterRestart.state == .paused)
        }
    }

    @Test("Job numbers are never used twice")
    func numbers() throws {
        try withStore { store in
            let first = try store.add(try request(), at: now)
            #expect(try store.add(try request(), at: now).id > first.id)
            #expect(try Store(folder: folder).add(try request(), at: now).id.number == first.id.number + 2)
        }
    }

    @Test("A job that ended leaves the queue and leads the history")
    func history() throws {
        try withStore { store in
            let jobs = try ["one", "two", "three"].map { try store.add(try request($0), at: now) }
            for (index, job) in jobs.prefix(2).enumerated() {
                try store.change(job.id) {
                    $0.state = index == 0 ? .failed : .finished
                    $0.endedAt = now.addingTimeInterval(Double(index))
                }
            }
            #expect(try store.queue().map(\.request.name) == ["three"])
            #expect(try store.history(limit: 10).map(\.request.name) == ["two", "one"])
            #expect(try store.history(limit: 1).count == 1)
        }
    }

    @Test("A frame is recorded once, and can be forgotten")
    func frames() throws {
        try withStore { store in
            let job = try store.add(try request(), at: now).id
            var frame = FrameRecord(
                job: job, frame: 7, state: .failed, files: [], attempts: 3, scene: "a1", at: now)
            try store.record(frame)
            frame.state = .done
            frame.files = ["0007.png"]
            frame.seconds = 71.5
            try store.record(frame)
            #expect(try store.frames(of: job) == [frame])
            try store.forget([7], of: job)
            #expect(try store.frames(of: job) == [])
        }
    }

    @Test("A change that fails changes nothing")
    func failedChange() throws {
        struct Refused: Error {}
        try withStore { store in
            let job = try store.add(try request(), at: now)
            #expect(throws: Refused.self) {
                try store.change(job.id) {
                    $0.state = .cancelled
                    throw Refused()
                }
            }
            #expect(try store.job(job.id) == job)
            #expect(try store.change(JobID(99)) { $0.state = .cancelled } == nil)
        }
    }

    @Test("Only the owner can open the folder")
    func permissions() throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try withStore { _ in
            let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
            #expect(attributes[.posixPermissions] as? Int == 0o700)
        }
    }

    @Test("Settings are kept, and go back to the usual value when removed")
    func settings() throws {
        try withStore { store in
            try store.set("gpu-jobs", to: "2")
            #expect(try Store(folder: folder).setting("gpu-jobs") == "2")
            try store.set("gpu-jobs", to: nil)
            #expect(try store.setting("gpu-jobs") == nil)
        }
    }
}
