import BullpenProtocol
import Foundation
import Testing

@testable import BullpenMac

@Suite("The files that a job reads", .timeLimit(.minutes(1)))
struct InputsTests {
    private let folder = URL(filePath: "/tmp/bullpen-\(UUID().uuidString)")
    private func path(_ name: String) -> String { folder.appending(path: name).path }
    private func save(_ name: String, _ text: String, at date: Date = Date()) throws {
        try Data(text.utf8).write(to: folder.appending(path: name))
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path(name))
    }

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    private func clean() { try? FileManager.default.removeItem(at: folder) }

    @Test("Every file that a command names counts, apart from what it may write and what is installed")
    func found() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(
            at: folder.appending(path: "Some.app/Contents"), withIntermediateDirectories: true)
        for name in [
            "shot.blend", "tree.blend", "look.py", "look.zsh", "city.scene", "render", "sky.exr", "cut.MOV",
            "a.wav", "{frame}.txt", "--odd", "Some.app/Contents/tool",
        ] { try save(name, name) }
        func files(_ command: String...) async throws -> [String] {
            let inputs = try await Inputs.of(command, in: folder.path)
            return inputs.map { String($0.file.dropFirst(folder.path.count + 1)) }
        }
        #expect(
            try await files("blender", "-b", "shot.blend", "-P", "look.py", "--", path("tree.blend"))
                == ["shot.blend", "look.py", "tree.blend"])
        #expect(try await files("blender", "-b", "--python", "./look.py") == ["look.py"])
        #expect(try await files("zsh", "look.zsh", "look.zsh") == ["look.zsh"])
        #expect(
            try await files("./render", "--scene=city.scene", "--empty=", "--odd") == [
                "render", "city.scene",
            ])
        #expect(try await files("render", "gone.sh", folder.path, "").isEmpty, "found in the PATH")
        #expect(try await files("x", "sky.exr", "--into=sky.exr", "cut.MOV", "a.wav", "{frame}.txt").isEmpty)
        #expect(try await files("/bin/sh", "look.zsh") == ["look.zsh"])
        #expect(try await files(path("Some.app/Contents/tool"), "shot.blend") == ["shot.blend"])
    }

    @Test(
        "A program that is installed on the Mac isn't a script of the owner",
        arguments: ["usr/bin", "bin", "sbin", "opt/some/bin", "Applications", "System", "Library"])
    func installed(_ place: String) {
        #expect(CommandLineText.files(in: ["/\(place)/render"], from: "/p").isEmpty)
        #expect(CommandLineText.files(in: ["./render"], from: "/\(place)").isEmpty)
        #expect(CommandLineText.files(in: ["/p/\(place)/render"], from: "/p") == ["/p/\(place)/render"])
    }

    @Test("A named file has to be there, whatever it is, and there is a limit")
    func named() async throws {
        defer { clean() }
        try save("look.py", "a")
        try save("colors.json", "b")
        try save("sky.exr", "c")
        func look(_ names: [String], _ command: [String] = ["python3", "look.py"]) async throws -> [InputFile]
        {
            try await Inputs.of(command, in: folder.path, named: names.map(path))
        }
        let inputs = try await look(["colors.json", "look.py", "colors.json", "sky.exr"])
        #expect(inputs.map(\.file) == [path("look.py"), path("colors.json"), path("sky.exr")])
        #expect(inputs[1].bytes == 1)
        for (names, words) in [
            (["none.json"], "There is no file"), ([""], "isn't a file"),
            ((0...100).map { "\($0)" }, "up to 100"),
        ] {
            let problem = await #expect(throws: Problem.self) { try await look(names) }
            #expect(problem?.code == .badRequest && problem?.message.contains(words) == true)
        }
        // A long command isn't refused for it, and never pushes out what somebody has named.
        let many = (1...120).map { "\($0).txt" }
        for name in many { try save(name, "1") }
        let most = try await look(["colors.json"], ["cat"] + many).map(\.file)
        #expect(most == many.prefix(99).map(path) + [path("colors.json")])
    }

    @Test("Files of an earlier job are watched again, and one that is gone doesn't keep it from being added")
    func earlier() async throws {
        defer { clean() }
        try save("sky.exr", "a")
        let inputs = try await Inputs.of([], in: folder.path, earlier: [path("sky.exr"), path("gone.json")])
        #expect(inputs.map(\.file) == [path("sky.exr")])
    }

    @Test("A file that was saved again, replaced or removed is noticed, and one that was only read isn't")
    func changes() async throws {
        defer { clean() }
        let before = Date(timeIntervalSinceNow: -600)
        let names = ["same", "again", "replaced", "gone"]
        for name in names { try save(name, "1", at: before) }
        let inputs = try await Inputs.of([], in: folder.path, named: names.map(path))
        // Messages have times to the second.
        let read = inputs.map { input in
            var input = input
            input.modifiedAt = Date(
                timeIntervalSince1970: input.modifiedAt.timeIntervalSince1970.rounded(.down))
            return input
        }
        #expect(await Inputs.changes(since: read) == Inputs.Found())
        _ = try Data(contentsOf: folder.appending(path: "same"))
        let now = Date()
        // The same contents, and nobody can tell.
        try save("again", "1", at: now)
        let old = before.addingTimeInterval(-86400)
        try save("replaced", "1", at: old)
        try FileManager.default.removeItem(atPath: path("gone"))
        let found = await Inputs.changes(since: read)
        #expect(found.changed.map(\.name) == ["again", "replaced", "gone"] && found.unknown.isEmpty)
        #expect(abs(try #require(found.changed[0].savedAt).timeIntervalSince(now)) < 1)
        #expect(found.changed[2].savedAt == nil)
        #expect(
            Reading.changes(found.changed, since: before) == [
                "again was saved again while the job was waiting",
                "replaced isn't the same file as when the job was submitted",
                "gone was no longer there when the job started",
            ])
    }

    @Test("What a job started with is said right after the files that were saved again")
    func newer() {
        let submitted = Date(timeIntervalSinceNow: -600)
        func lines(_ files: [(String, Date?)]) -> [String] {
            Reading.changes(
                files.map { FileChange(file: "/a/\($0.0)", savedAt: $0.1) }, since: submitted,
                start: "The job started with")
        }
        let gone = "a was no longer there when the job started"
        #expect(
            lines([("a", nil), ("b", Date())]) == [
                "b was saved again while the job was waiting. The job started with the newer version", gone,
            ])
        #expect(
            lines([("b", Date()), ("a", nil), ("c", Date())]) == [
                "b was saved again while the job was waiting",
                "c was saved again while the job was waiting. The job started with the newer versions", gone,
            ])
        #expect(lines([("a", nil)]) == [gone])
        #expect(!lines([("b", submitted - 60)])[0].contains("newer"))
        let many = lines([("a", nil)] + (1...100).map { ("\($0)", Date()) })
        #expect(many.count == 4 && many[2].hasSuffix("The job started with the newer versions"))
        #expect(many[3] == "98 more files weren't the same any more")
    }

    @Test("A drive that doesn't answer holds up nobody for long, and hides nothing about the others")
    func slowDrive() async throws {
        defer { clean() }
        let slow = folder.appending(path: "slow")
        try FileManager.default.createDirectory(at: slow, withIntermediateDirectories: true)
        try save("slow/scene.blend", "1", at: Date(timeIntervalSinceNow: -600))
        try save("look.py", "1", at: Date(timeIntervalSinceNow: -600))
        let inputs = try await Inputs.of(
            [], in: folder.path, named: [path("slow/scene.blend"), path("look.py")])
        try save("look.py", "2")
        let drive = DispatchSemaphore(value: 0)
        defer { drive.signal() }
        _ = await DriveWork.shared.run(
            in: Inputs.place(of: slow.path), patience: .milliseconds(1), wait: .init()
        ) { _ in drive.wait() }
        let began = ContinuousClock.now
        let found = await Inputs.changes(since: inputs)
        #expect(ContinuousClock.now - began < .seconds(20))
        #expect(found.changed.map(\.name) == ["look.py"] && found.unknown == [path("slow/scene.blend")])
    }
}
