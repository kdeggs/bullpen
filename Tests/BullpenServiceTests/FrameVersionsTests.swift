import BullpenCore
import BullpenFrames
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
    }
}
