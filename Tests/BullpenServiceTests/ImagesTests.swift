import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

@Suite("Keeping the images of scripts")
final class ImagesTests {
    private let root = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private let store: Store
    private var folder: URL { root.appending(path: "home/images") }

    init() throws { store = try Store(folder: root.appending(path: "home")) }
    deinit {
        chmod(folder.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }

    private func job(_ state: JobRecord.State = .rendering) throws -> JobID {
        let request = JobRecord.Request(
            name: "look", command: ["x"], directory: "/", environment: [:], sender: Sender(name: "You"),
            folder: nil, frames: nil, workload: .gpu, waitsFor: [], allowPauses: true)
        let job = try store.add(request, at: Date()).id
        try store.change(job) { ($0.state, $0.endedAt) = (state, state.hasEnded ? Date() : nil) }
        return job
    }
    private func add(_ name: String, to job: JobID, room: Int64 = Store.mostImageBytes) throws {
        try store.add(.pretend(job, file: "/\(name).png"), type: "png", at: Date(), room: room)
    }
    private func names(_ job: JobID) throws -> [String] { try store.images(of: job).map(\.file) }
    private func there() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }
    private func write(_ name: String, in folder: URL? = nil) throws {
        try Data("mine".utf8).write(to: (folder ?? self.folder).appending(path: name))
    }

    @Test("Nothing is stored in or deleted from a folder that is a link, and the records stay")
    func linkedFolder() throws {
        let job = try job()
        try add("a", to: job)
        let elsewhere = root.appending(path: "elsewhere")
        try FileManager.default.moveItem(at: folder, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        try write("job-9-9.png", in: elsewhere)
        let problem = #expect(throws: Problem.self) { try add("b", to: job) }
        #expect(problem?.code == .notPossibleNow && problem?.message.contains("is a link") == true)
        #expect(throws: ImageFolder.Failure.self) { try store.tidyImages() }
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).sorted()
                == ["job-1-1.png", "job-9-9.png"])
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: elsewhere, to: folder)
        #expect(try names(job) == ["/a.png"])

        try FileManager.default.removeItem(at: folder)
        try Data("mine".utf8).write(to: folder)
        #expect(throws: Problem.self) { try add("b", to: job) }
        #expect(try Data(contentsOf: folder) == Data("mine".utf8))
    }

    @Test("A file that is there already is never replaced, and neither is what a link there leads to")
    func takenNames() throws {
        let job = try job()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try write("job-1-1.png")
        let letter = root.appending(path: "letter.txt")
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "job-1-2.png"), withDestinationURL: letter)
        try add("a", to: job)
        let image = try #require(try store.image(of: job))
        #expect(image.copyFile.hasSuffix("/job-1-3.png"))
        #expect(FileManager.default.contents(atPath: image.copyFile) == tinyPNG)
        #expect(try Data(contentsOf: folder.appending(path: "job-1-1.png")) == Data("mine".utf8))
        #expect(!FileManager.default.fileExists(atPath: letter.path))
    }

    @Test("Tidying deletes copies without a record and records without a copy, and only regular files")
    func tidy() throws {
        let job = try job()
        for name in ["a", "b", "c"] { try add(name, to: job) }
        for name in ["job-9-99.jpg", "notes.txt"] { try write(name) }
        let album = folder.appending(path: "job-8-1.png")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        try write("mine.txt", in: album)
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "job-8-2.png"), withDestinationURL: album)
        try FileManager.default.removeItem(at: folder.appending(path: "job-1-3.png"))
        #expect(try names(job) == ["/b.png", "/a.png"])
        #expect(try store.image(of: job)?.file == "/b.png", "the newest one that is left")
        try store.tidyImages()
        #expect(
            try there() == ["job-1-1.png", "job-1-2.png", "job-8-1.png", "job-8-2.png", "notes.txt"])
        #expect(FileManager.default.fileExists(atPath: album.appending(path: "mine.txt").path))
        // The record of the lost one is gone as well, so that it doesn't come back with a file of that name.
        try tinyPNG.write(to: folder.appending(path: "job-1-3.png"))
        #expect(try names(job) == ["/b.png", "/a.png"])
    }

    @Test("A folder that can't be read costs no record, and one that is gone has no copies")
    func unreadable() throws {
        let job = try job()
        try add("a", to: job)
        chmod(folder.path, 0)
        #expect(throws: ImageFolder.Failure.self) { try store.tidyImages() }
        chmod(folder.path, 0o700)
        #expect(try names(job) == ["/a.png"])
        try FileManager.default.moveItem(at: folder, to: root.appending(path: "away"))
        try store.tidyImages()
        try FileManager.default.moveItem(at: root.appending(path: "away"), to: folder)
        #expect(try names(job).isEmpty)
    }

    @Test("Without room for all copies the oldest go, but never the newest of a job that hasn't ended")
    func room() throws {
        let size = Int64(tinyPNG.count)
        let (open, ended) = (try job(), try job(.finished))
        for name in ["a", "b"] { try add(name, to: open) }
        for name in ["c", "d", "e"] { try add(name, to: ended) }
        #expect(try there().count == 5)
        try add("f", to: ended, room: 4 * size)
        #expect(try names(open) == ["/b.png"] && names(ended) == ["/f.png", "/e.png", "/d.png"])
        #expect(try there().count == 4)
        try add("g", to: ended, room: 2 * size)
        #expect(try names(open) == ["/b.png"] && names(ended) == ["/g.png"])
        #expect(try there().count == 2)
        // Once its job has ended, it goes like any other.
        try store.change(open) { $0.state = .finished }
        try store.tidyImages(room: size)
        #expect(try names(open).isEmpty && names(ended) == ["/g.png"])
        #expect(try there().count == 1)
    }

    @Test("The same image again takes the place of the newest one")
    func twice() throws {
        let job = try job()
        func add(_ file: String, bytes: Int64 = 5, saved: Double = 0) throws {
            var ask = ImageAsk.pretend(job, file: file)
            (ask.bytes, ask.modifiedAt) = (bytes, Date(timeIntervalSince1970: 1_800_000_000 + saved))
            try store.add(ask, type: "png", at: Date())
        }
        try add("/a.png")
        try add("/a.png")
        #expect(try names(job) == ["/a.png"] && there().count == 1)
        // Saved again, or with another size, it is another image.
        try add("/a.png", saved: 1)
        try add("/a.png", bytes: 6, saved: 1)
        try add("/b.png", bytes: 6, saved: 1)
        #expect(try names(job).count == 4)
        try add("/a.png", bytes: 6, saved: 1)
        #expect(try names(job).count == 5, "only the newest one counts")
        let other = try self.job()
        try store.add(.pretend(other, file: "/c.png"), type: "png", at: Date())
        try store.add(.pretend(job, file: "/c.png"), type: "png", at: Date())
        #expect(try names(other).count == 1 && names(job).count == 6)
    }

    @Test("An image that arrives once its job was removed leaves nothing behind")
    func removedMeanwhile() throws {
        let job = try job(.finished)
        try add("a", to: job)
        #expect(try store.removeFromLists([job]) == 1)
        let problem = #expect(throws: Problem.self) { try add("b", to: job) }
        #expect(problem?.code == .notPossibleNow)
        #expect(throws: Problem.self) { try add("b", to: JobID(99)) }
        #expect(try names(job).isEmpty && there().isEmpty)
    }
}
