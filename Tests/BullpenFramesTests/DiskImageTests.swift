import Foundation
import Testing

@testable import BullpenFrames

/// A small drive in a file, which can be filled and unplugged.
private final class TestDrive {
    let folder: TestFolder
    var url: URL { folder.url.appending(path: "drive", directoryHint: .isDirectory) }
    private var device: String?
    private var image: URL { folder.url.appending(path: "image.dmg") }

    init(_ fileSystem: String) throws {
        folder = try TestFolder()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try run("create", "-size", "20m", "-fs", fileSystem, "-volname", "TestDrive", image.path)
        try connect()
    }

    deinit { try? unplug() }

    func connect() throws {
        let output = try run("attach", "-nobrowse", "-noautoopen", "-mountpoint", url.path, image.path)
        // The first line names the whole drive, and the ones after it its parts.
        device = output.split(whereSeparator: \.isWhitespace).first.map(String.init)
    }

    /// Without waiting for open files, like pulling the cable. Only ever the drive that was connected here.
    func unplug() throws {
        guard let device else { return }
        try run("detach", device, "-force")
        self.device = nil
    }

    @discardableResult
    private func run(_ arguments: String...) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = pipe
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        return String(decoding: output, as: UTF8.self)
    }
}

/// These attach disk images of their own, so they only run when asked: `BULLPEN_DISK_IMAGES=1 make test`.
@Suite(
    "On other drives", .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["BULLPEN_DISK_IMAGES"] != nil))
struct DiskImageTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Killed: Error {}

    private func write(_ text: String, _ path: String, on drive: TestDrive) throws {
        let url = drive.url.appending(path: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func text(_ path: String, on drive: TestDrive) -> String? {
        try? String(contentsOf: drive.url.appending(path: path), encoding: .utf8)
    }

    @Test(
        "Frames are placed, replaced, restored and recovered on real file systems",
        arguments: [
            ("APFS", true, true), ("HFS+", true, false), ("ExFAT", false, false),
            ("MS-DOS FAT16", false, false),
        ])
    func placing(_ fileSystem: String, exclusive: Bool, swap: Bool) throws {
        let drive = try TestDrive(fileSystem)
        #expect(try FileMoves().abilities(in: drive.url) == .init(exclusive: exclusive, swap: swap))

        for step in 0..<60 {
            try write("old", "a/1.txt", on: drive)
            try write("new", ".bullpen/staging/frame/a/1.txt", on: drive)
            let count = Counter(limit: step)
            let moves = FileMoves(beforeStep: { _ in if count.isOver() { throw Killed() } })
            do {
                _ = try FramePlacer(output: drive.url, moves: moves).place("frame", replacing: true, now: now)
            } catch is Killed {}
            let recovery = try FramePlacer(output: drive.url).recover()
            #expect(recovery.unfinished.isEmpty && recovery.missing.isEmpty)

            let kept = try ReplacedFrames.all(in: drive.url)
            if let replaced = kept.first {
                #expect(text("a/1.txt", on: drive) == "new")
                #expect(text(".bullpen/replaced/\(replaced.name)/a/1.txt", on: drive) == "old")
                if step % 10 == 0 {
                    _ = try FramePlacer(output: drive.url).restore(replaced, now: now)
                    #expect(text("a/1.txt", on: drive) == "old")
                }
            } else {
                #expect(text("a/1.txt", on: drive) == "old")
            }
            for replaced in try ReplacedFrames.all(in: drive.url) {
                try ReplacedFrames.delete(replaced.name, in: drive.url)
            }
        }
    }

    private final class Counter: @unchecked Sendable {
        private var left: Int
        init(limit: Int) { left = limit }
        func isOver() -> Bool {
            left -= 1
            return left < 0
        }
    }

    @Test("A full drive and an unplugged drive are noticed, and the same drive is known when it returns")
    func trouble() throws {
        let drive = try TestDrive("APFS")
        let output = drive.url.appending(path: "frames")
        let before = try OutputFolder.check(output)
        #expect(before.volume.name == "TestDrive")
        #expect(before.volume.isRemovable)
        #expect(before.freeBytes < 21_000_000)

        let filler = drive.url.appending(path: "filler")
        try Data().write(to: filler)
        let file = try FileHandle(forWritingTo: filler)
        var isFull = false
        for _ in 0..<2000 where !isFull {
            // Smaller and smaller pieces fit until the drive is really full.
            for size in [1 << 20, 1 << 16, 1 << 12] {
                do {
                    try file.write(contentsOf: Data(repeating: 1, count: size))
                    try file.synchronize()
                    break
                } catch {}
            }
            do { _ = try OutputFolder.check(output) } catch FolderProblem(folder: "frames", kind: .full) {
                isFull = true
            }
        }
        #expect(isFull)
        try file.close()
        try FileManager.default.removeItem(at: filler)

        try drive.unplug()
        // The empty folder is still there, on the startup disk.
        #expect(throws: FolderProblem.self) { try OutputFolder.check(output, on: before.volume) }
        try drive.connect()
        #expect(try OutputFolder.check(output, on: before.volume).volume == before.volume)
    }
}
