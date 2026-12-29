import BullpenCore
import BullpenFrames
import BullpenPrograms
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

@Suite("Other versions of a frame")
struct FrameVersionsTests {
    @Test(
        "Replaced versions and the same frame of the same shot are found, the newest first, and nothing else")
    func list() async throws {
        let root = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store(folder: root.appending(path: "home"))
        func job(_ name: String, _ folder: String, frames: Int) async throws -> JobRecord {
            let request = JobRecord.Request(
                name: name, command: ["x"], directory: "/", environment: [:], sender: Sender(name: "You"),
                folder: root.appending(path: folder).path, frames: FrameSet(1...frames), workload: .gpu,
                waitsFor: [],
                allowPauses: true)
            let job = try store.add(request, at: Date())
            let worker = PretendWorker(frames: "1-\(frames)")
            #expect(await JobRun(job.id, store: store, worker: worker).run { false } == .finished)
            return try #require(try store.job(job.id))
        }
        let early = try await job("shot", "early", frames: 2)
        _ = try await job("title", "title", frames: 2)
        let late = try await job("shot", "late", frames: 3)
        try store.change(late.id) {
            $0.findings.again = .init(frames: FrameSet([2]), before: .init(state: .finished))
        }
        #expect(await JobRun(late.id, store: store, worker: PretendWorker()).run { false } == .finished)

        let versions = FrameVersions(store: store)
        let two = try await versions.list(late, 2)
        #expect(two.map(\.job) == [nil, early.id])
        #expect(two[0].file.contains(".bullpen/replaced/") && two[1].file.hasSuffix("/early/2.png"))
        #expect(two.allSatisfy { FileManager.default.fileExists(atPath: $0.file) })
        for frame in [3, 99] { #expect(try await versions.list(late, frame).isEmpty) }
        #expect(try await versions.list(early, 1).map(\.job) == [late.id])

        // Each version keeps the look of the scene that rendered it.
        let old = try #require(try store.replaced().first)
        try store.change(late.id) {
            $0.findings.scene?.look = "/new.png"
            $0.findings.looks = ["before": "/old.png", "now": "/new.png"]
        }
        var known = old
        known.scene = "before"
        try store.record(known)
        #expect(try store.replaced() == [known])
        for var frame in try store.frames(of: late.id) {
            frame.scene = frame.frame == 1 ? "before" : "now"
            try store.record(frame)
        }
        #expect(try await versions.list(try #require(try store.job(late.id)), 2)[0].look == "/old.png")
        #expect(try await versions.list(early, 1)[0].look == "/old.png")
        let engine = try Engine(store: store, mac: PretendMac()) { _ in throw NeverHappened(what: "a start") }
        let frames = try #require(try await engine.frames(of: late.id, since: nil).frames)
        #expect(frames.map(\.look) == ["/old.png", nil, nil])
    }

    @Test("Two scenes with the same sky aren't the same shot, and one scene under two names is")
    func sameShot() {
        func job(_ name: String, _ scene: String, _ files: [String]) -> JobRecord {
            var job = JobRecord(
                id: JobID(1),
                request: .init(
                    name: name, command: ["blender", "-b", scene, "-a"], directory: "/shots",
                    environment: [:],
                    sender: Sender(name: "You"), workload: .gpu, waitsFor: [], allowPauses: true),
                state: .finished, placement: .automatic, placedAt: Date(), addedAt: Date(), isApproved: false)
            job.findings.scene = SceneFacts()
            job.findings.scene?.files = files
            return job
        }
        let sky = "/assets/studio.hdr"
        let one = job("one", "one.blend", [sky, "/shots/one.blend"])
        #expect(!FrameVersions.isSameShot(one, job("two", "/shots/two.blend", [sky, "/shots/two.blend"])))
        let (a, b) = ("/a/scene.blend", "/b/scene.blend")
        #expect(
            !FrameVersions.isSameShot(job("scene", a, [a]), job("scene", b, [b])),
            "only the files are called alike")
        #expect(FrameVersions.isSameShot(job("Opening", a, [a]), job("Opening", b, [b])))
        #expect(FrameVersions.isSameShot(one, job("night", "/shots/one.blend", [sky, "/shots/one.blend"])))
    }
}
