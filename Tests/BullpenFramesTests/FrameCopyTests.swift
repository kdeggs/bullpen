import Foundation
import Testing

@testable import BullpenFrames

@Suite("Copies of frames")
final class FrameCopyTests {
    private let root = URL.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private var source: URL { root.appending(path: "frames", directoryHint: .isDirectory) }
    private var target: URL { root.appending(path: "copies/shot", directoryHint: .isDirectory) }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func write(_ text: String, _ name: String, in folder: URL) throws {
        let file = folder.appending(path: name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    private func there() throws -> [String: String] {
        let names = (try? FileManager.default.subpathsOfDirectory(atPath: target.path)) ?? []
        return Dictionary(
            uniqueKeysWithValues: names.compactMap { name in
                (try? String(contentsOf: target.appending(path: name), encoding: .utf8)).map { (name, $0) }
            })
    }

    @Test("All files of a frame arrive in the same places, and copying again changes nothing")
    func copy() throws {
        try write("image", "0001.png", in: source)
        try write("depth", "depth/0001.exr", in: source)
        let files = ["0001.png", "depth/0001.exr"]
        let copy = FrameCopy(from: source, to: target)
        let digest = try FrameDigest.of(files, in: source)
        #expect(try copy.copy(files, digest: digest).digest == digest)
        #expect(try there() == ["0001.png": "image", "depth/0001.exr": "depth"])
        let before = try FileManager.default.attributesOfItem(atPath: target.appending(path: "0001.png").path)
        #expect(try copy.copy(files, digest: digest).digest == digest)
        let after = try FileManager.default.attributesOfItem(atPath: target.appending(path: "0001.png").path)
        #expect(before[.systemFileNumber] as? Int == after[.systemFileNumber] as? Int)
    }

    @Test("An earlier copy of the frame is replaced, and nothing else ever is")
    func replace() throws {
        try write("first", "0001.png", in: source)
        let copy = FrameCopy(from: source, to: target)
        let first = try copy.copy(["0001.png"], digest: nil)
        try write("second", "0001.png", in: source)
        #expect(throws: FrameCopy.Problem.inTheWay("0001.png")) { try copy.copy(["0001.png"], digest: nil) }
        let second = try copy.copy(["0001.png"], digest: nil, earlier: first.files)
        #expect(second != first)
        #expect(try there() == ["0001.png": "second"])
        // Somebody worked on the copy.
        try write("mine", "0001.png", in: target)
        try write("third", "0001.png", in: source)
        #expect(throws: FrameCopy.Problem.inTheWay("0001.png")) {
            try copy.copy(["0001.png"], digest: nil, earlier: second.files)
        }
        #expect(try there() == ["0001.png": "mine"])
    }

    @Test("A frame that has changed since it was rendered isn't copied")
    func changed() throws {
        try write("rendered", "0001.png", in: source)
        let digest = try FrameDigest.of(["0001.png"], in: source)
        try write("painted over", "0001.png", in: source)
        #expect(throws: FrameCopy.Problem.changed("0001.png")) {
            try FrameCopy(from: source, to: target).copy(["0001.png"], digest: digest)
        }
        #expect(try there().isEmpty)
        #expect(throws: FrameCopy.Problem.sameFolder) {
            try FrameCopy(from: source, to: source).copy(["0001.png"], digest: nil)
        }
    }

    @Test("Stopped at any step, it leaves no half file, and the next try ends well")
    func interrupted() throws {
        struct Cut: Error {}
        try write("image", "0001.png", in: source)
        try write("depth", "depth/0001.exr", in: source)
        let files = ["0001.png", "depth/0001.exr"]
        for stop in 1...40 {
            try? FileManager.default.removeItem(at: target)
            let left = Counter(stop)
            var copy = FrameCopy(from: source, to: target)
            copy.moves.beforeStep = { _ in if left.next() == 0 { throw Cut() } }
            let isDone = (try? copy.copy(files, digest: nil)) != nil
            // Whatever is there under its name is whole.
            for (name, text) in try there() {
                #expect(text == (name == "0001.png" ? "image" : "depth"), "\(name)")
            }
            _ = try FrameCopy(from: source, to: target).copy(files, digest: nil)
            #expect(try there() == ["0001.png": "image", "depth/0001.exr": "depth"])
            // The same while it replaces both.
            let earlier = try FrameCopy(from: source, to: target).copy(files, digest: nil).files
            for name in files { try write("new", name, in: source) }
            let again = Counter(stop)
            copy.moves.beforeStep = { _ in if again.next() == 0 { throw Cut() } }
            _ = try? copy.copy(files, digest: nil, earlier: earlier)
            for text in try there().values { #expect(["image", "depth", "new"].contains(text)) }
            _ = try FrameCopy(from: source, to: target).copy(files, digest: nil, earlier: earlier)
            #expect(try there() == ["0001.png": "new", "depth/0001.exr": "new"])
            try write("image", "0001.png", in: source)
            try write("depth", "depth/0001.exr", in: source)
            if isDone { return }
        }
        Issue.record("It never ran to its end")
    }
}

private final class Counter: @unchecked Sendable {
    private var left: Int
    init(_ left: Int) { self.left = left }
    func next() -> Int {
        left -= 1
        return left
    }
}
