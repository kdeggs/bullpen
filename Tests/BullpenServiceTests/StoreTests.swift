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

    @Test(
        "A queue file from any version before keeps its jobs, and learns what is new",
        arguments: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11])
    func olderFile(version: Int) throws {
        let file = folder.appending(path: "bullpen.sqlite").path
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            _ = try Store(folder: folder).add(try request(), at: now)
        }
        do {
            let old = try Database(path: file)
            try old.run("DROP TABLE image")
            if version < 11 {
                try old.run("DROP TABLE request")
                try old.run(
                    """
                    CREATE TABLE request (
                        id INTEGER PRIMARY KEY AUTOINCREMENT, state TEXT NOT NULL, kind TEXT NOT NULL,
                        job INTEGER NOT NULL REFERENCES job (id) ON DELETE CASCADE, placement TEXT,
                        ahead INTEGER, sender TEXT NOT NULL, why TEXT, at REAL NOT NULL, answeredAt REAL,
                        frames TEXT)
                    """)
                try old.run("CREATE INDEX requestState ON request (state, id)")
            }
            if version >= 7 {
                try old.run(
                    "INSERT INTO request (id, state, kind, job, sender, at, frames) VALUES (7, 'open', 'rerender', 1, ?, 5, '1-3')",
                    [.text(#"{"name": "Codex"}"#)])
            }
            if version < 9 { try old.run("ALTER TABLE replaced DROP COLUMN scene") }
            if version < 8 {
                try old.run("DROP TABLE replaced")
                try old.run("ALTER TABLE frame DROP COLUMN stamp")
            }
            if version < 7 {
                try old.run("DROP TABLE mark")
                try old.run("ALTER TABLE request DROP COLUMN frames")
                try old.run("ALTER TABLE frame DROP COLUMN isAgain")
            }
            if version < 6 { try old.run("DROP TABLE look") }
            if version < 5 {
                try old.run("DROP TABLE copy")
                try old.run("ALTER TABLE frame DROP COLUMN bytes")
            }
            if version < 4 { try old.run("DROP TABLE preset") }
            if version < 3 { try old.run("DROP TABLE request") }
            if version < 2 { try old.run("DROP TABLE gpuReset") }
            try old.run("PRAGMA user_version = \(version)")
        }
        let store = try Store(folder: folder)
        #expect(try store.queue().count == 1)
        #expect(try store.image(of: JobID(1)) == nil)
        try store.add(.pretend(JobID(1)), type: "png", at: now)
        #expect(try store.image(of: JobID(1))?.file == "/projects/one/look.png")
        try store.record(gpuReset: now)
        try store.record(gpuReset: now)
        #expect(try store.gpuResets() == [now] && store.presets().isEmpty)
        if version >= 7 {
            let kept = try #require(try store.request(7))
            #expect(kept.job == JobID(1) && kept.frames == FrameSet(1...3) && kept.sender.name == "Codex")
            _ = try store.change(request: 7, from: .open, to: .declined, at: now)
        }
        let request = try store.add(
            .init(
                kind: .move, job: JobID(1), placement: .byHand(.after(JobID(1))),
                sender: Sender(name: "Codex"), at: now))
        #expect(try store.openRequests() == [request])
        #expect(try store.change(request: request.id, from: .open, to: .allowed, at: now))
        #expect(
            try !store.change(request: request.id, from: .open, to: .declined, at: now),
            "only one answer counts")
        #expect(try store.request(request.id)?.answeredAt == now)
    }

    /// Does the second part with the queue as the next service finds it.
    private func acrossRestart<Kept>(_ before: (Store) throws -> Kept, _ after: (Store, Kept) throws -> Void)
        throws
    {
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = try before(try Store(folder: folder))
        try after(try Store(folder: folder), kept)
    }

    @Test("Two services can't use the same queue")
    func onlyOne() throws {
        try withStore { _ in
            let failure = #expect(throws: Store.InUse.self) {
                _ = try Store(folder: folder, patience: .milliseconds(100))
            }
            #expect(failure?.description == "Another Bullpen service is using this queue")
        }
    }

    @Test("A job comes back exactly as it was, after the service starts again")
    func survivesARestart() throws {
        try acrossRestart { store in
            let job = try store.add(try request(), placement: .byHand(.after(JobID(3))), at: now)
            let changed = try store.change(job.id) {
                $0.state = .needsApproval
                $0.startedAt = now.addingTimeInterval(5)
                $0.reason = "Test frames are ready"
            }
            return (try #require(changed), store.id)
        } _: { store, before in
            let (job, queue) = (try store.job(before.0.id), try store.queue())
            #expect(job == before.0)
            #expect(queue == [before.0])
            #expect(store.id == before.1)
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
        try acrossRestart { store in
            let first = try store.add(try request(), at: now)
            #expect(try store.add(try request(), at: now).id > first.id)
            return first
        } _: { store, first in
            let third = try store.add(try request(), at: now)
            #expect(third.id.number == first.id.number + 2)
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
        try acrossRestart { store in
            try store.set("gpu-jobs", to: "2")
        } _: { store, _ in
            let kept = try store.setting("gpu-jobs")
            #expect(kept == "2")
            try store.set("gpu-jobs", to: nil)
            let removed = try store.setting("gpu-jobs")
            #expect(removed == nil)
        }
    }
}
