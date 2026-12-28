import Foundation
import Testing

@testable import BullpenFrames

@Suite("Replaced frames")
struct ReplacedFramesTests {
    let folder: TestFolder
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 86_400

    init() throws { folder = try TestFolder() }

    /// Replaces a frame at a given time and returns what was kept.
    private func replace(_ name: String, at date: Date) throws -> ReplacedFrames {
        try folder.write(Data("old".utf8), name)
        let placer = FramePlacer(output: folder.url, moves: FileMoves(waitsForDisk: false))
        _ = try placer.makeStagingFolder(for: "frame")
        try folder.write(Data("new".utf8), ".bullpen/staging/frame/\(name)")
        return try #require(try placer.place("frame", replacing: true, now: date).placed.replaced)
    }

    @Test("Only frames past their time are listed, and listing deletes nothing")
    func expired() throws {
        let first = try replace("a.txt", at: start)
        let second = try replace("a.txt", at: start + 5 * day)
        let contents = try folder.contents()
        func expired(after days: Double) throws -> [ReplacedFrames] {
            try ReplacedFrames.expired(in: folder.url, olderThan: 7 * day, now: start + days * day)
        }
        #expect(try expired(after: 7) == [])
        #expect(try expired(after: 8) == [first])
        #expect(try expired(after: 13) == [first, second])
        // The clock was set back.
        #expect(try expired(after: -30) == [])
        #expect(try folder.contents() == contents)
        #expect(
            try ReplacedFrames.expired(in: folder.url.appending(path: "none"), olderThan: 0, now: start) == []
        )
    }

    @Test("Deleting removes one replaced frame and nothing else")
    func delete() throws {
        let first = try replace("a.txt", at: start)
        let second = try replace("a.txt", at: start)
        #expect(first.name != second.name)
        try ReplacedFrames.delete(first.name, in: folder.url)
        #expect(try ReplacedFrames.all(in: folder.url) == [second])
        #expect(try Data(contentsOf: folder.url.appending(path: "a.txt")) == Data("new".utf8))
    }

    @Test("A frame that can't be deleted stays listed, with a plain reason")
    func deletionFails() throws {
        let kept = try replace("sub/a.txt", at: start)
        let locked = folder.url.appending(path: ".bullpen/replaced/\(kept.name)/sub").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked) }
        #expect(throws: PlacementProblem.system(file: "sub", code: EACCES)) {
            try ReplacedFrames.delete(kept.name, in: folder.url)
        }
        #expect(try ReplacedFrames.all(in: folder.url) == [kept])
    }

    @Test("Deleting refuses everything outside the folder for replaced frames")
    func refusals() throws {
        _ = try replace("a.txt", at: start)
        try folder.write(Data("staged".utf8), ".bullpen/staging/other/b.txt")
        try FileManager.default.createSymbolicLink(
            at: folder.url.appending(path: ".bullpen/replaced/link"), withDestinationURL: folder.url)
        let contents = try folder.contents()
        for name in ["", ".", "..", "../staging", "../../a.txt", folder.url.path, "none", "link", "link/"] {
            #expect(throws: PlacementProblem.self, "\(name)") {
                try ReplacedFrames.delete(name, in: folder.url)
            }
        }
        #expect(try folder.contents() == contents)
    }

    @Test("Deleting refuses frames that an unfinished move needs")
    func needed() throws {
        let kept = try replace("a.txt", at: start)
        let record = MoveRecord(
            id: "frame", date: start, source: "replaced/\(kept.name)", keep: "later", files: [],
            canMoveExclusively: true, canSwap: true)
        try folder.write(try JSONEncoder().encode(record), ".bullpen/moving/frame.json")
        #expect(throws: PlacementProblem.interrupted("frame")) {
            try ReplacedFrames.delete(kept.name, in: folder.url)
        }
        #expect(try ReplacedFrames.all(in: folder.url) == [kept])
    }

    @Test("Folders without a record are never listed, because nobody knows what they are")
    func foreignFolder() throws {
        try folder.write(Data("x".utf8), ".bullpen/replaced/something/file")
        #expect(try ReplacedFrames.all(in: folder.url) == [])
    }
}
