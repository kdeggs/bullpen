import Foundation
import Testing

@testable import BullpenPrograms

@Suite("Reading a plug-in")
struct PluginTests {
    private let folder = FileManager.default.temporaryDirectory.appending(
        path: "bullpen-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, mode) in [("driver.py", 0o755), ("notes.txt", 0o644)] {
            let file = folder.appending(path: name)
            try Data().write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
    }
    private func remove() { try? FileManager.default.removeItem(at: folder) }

    /// A complete `plugin.json`, apart from these changes and the key that is left out.
    private func read(_ changes: [String: Any] = [:], without left: String? = nil) throws -> Plugin {
        var entries: [String: Any] = [
            "format": 1, "name": "Sample", "version": "1.0", "programs": ["sampler"],
            "driver": ["./driver.py"],
        ]
        for (key, value) in changes { entries[key] = value }
        if let left { entries[left] = nil }
        return try read(text: JSONSerialization.data(withJSONObject: entries))
    }
    private func read(text: Data) throws -> Plugin {
        try text.write(to: folder.appending(path: Plugin.fileName))
        return try Plugin(folder: folder)
    }
    private func problem(_ changes: [String: Any] = [:], without left: String? = nil) -> String? {
        do {
            _ = try read(changes, without: left)
            return nil
        } catch { return (error as? Plugin.Problem)?.sentence ?? "\(error)" }
    }

    @Test("The driver takes the place of the program, in front of the whole command")
    func driven() throws {
        defer { remove() }
        let plugin = try read(["programs": ["Sampler", "sampler-2"], "gpu": false, "later": ["x"]])
        #expect(plugin.name == "Sample" && plugin.version == "1.0" && !plugin.usesGPU)
        #expect(plugin.takes(["/opt/SAMPLER", "a"]) && plugin.takes(["sampler-2"]))
        #expect(!plugin.takes(["sampler.py"]) && !plugin.takes(["x", "sampler"]) && !plugin.takes([]))
        #expect(
            plugin.driven(["/opt/sampler", "scene one"]) == [
                folder.path + "/driver.py", "/opt/sampler", "scene one",
            ])
        let other = try read(["driver": ["python3", "-B", "./driver.py", "lib/x"]])
        #expect(other.driven(["s"]) == ["python3", "-B", folder.path + "/driver.py", "lib/x", "s"])
        #expect(other.usesGPU, "careful, if nobody says")
    }

    @Test(
        "A missing value and a wrong one are named",
        arguments: [
            ("format", "1"), ("name", 7), ("name", ""), ("name", ".hidden"), ("name", "a/b"),
            ("name", "a\nb"),
            ("version", 1.0), ("version", " "), ("programs", "sampler"), ("programs", [String]()),
            ("programs", ["bin/sampler"]), ("programs", [1]), ("driver", "./driver.py"),
            ("driver", [String]()), ("driver", ["bin/driver.py"]), ("driver", [""]), ("gpu", "yes"),
            ("gpu", 1),
            ("format", 1.5), ("format", true), ("format", 0),
        ] as [(String, any Sendable)])
    func wrong(_ key: String, _ value: any Sendable) {
        defer { remove() }
        #expect(
            problem([key: value])?.hasPrefix("\(key) in plugin.json has a wrong value. It takes ") == true)
        if key != "gpu" {
            #expect(problem(without: key)?.hasPrefix("plugin.json has no \(key). It takes ") == true)
        }
    }

    @Test(
        "A plug-in can't take what all kinds of commands begin with",
        arguments: [
            "sh", "Bash", "env", "python", "python3", "python3.13", "python3-intel64", "node", "osascript",
            "timeout", "ssh", "conda",
        ])
    func general(_ program: String) {
        defer { remove() }
        #expect(
            problem(["programs": ["sampler", program]])?.hasPrefix("A plug-in can't take \(program), because")
                == true)
        #expect(problem(["programs": ["pythonic", "shader", "envmap"]]) == nil)
    }

    @Test("A newer format is refused with the reason, whatever else is in it")
    func newer() {
        defer { remove() }
        #expect(
            problem(["format": 2, "name": 5])
                == "This plug-in uses format 2, and this version of Bullpen reads up to 1. Update Bullpen to use it"
        )
    }

    @Test(
        "Programs that Bullpen handles itself can't be taken",
        arguments: ["blender", "FFmpeg", "bullpen", "blender-5.2", "ffmpeg-8"])
    func taken(_ name: String) {
        defer { remove() }
        #expect(problem(["programs": ["sampler", name]])?.contains("can't take \(name)") == true)
        #expect(problem(["name": name])?.contains("can't be called \(name)") == true)
    }

    @Test("A driver has to be there, inside the folder, and allowed to run")
    func driver() {
        defer { remove() }
        #expect(problem(["driver": ["./none.py"]])?.contains("no such file") == true)
        #expect(problem(["driver": ["python3", "./none.py"]])?.contains("no such file") == true)
        #expect(problem(["driver": ["./../driver.py"]])?.contains("leads out") == true)
        #expect(problem(["driver": ["./notes.txt"]])?.contains("chmod +x ./notes.txt") == true)
        #expect(problem(["driver": ["python3", "./notes.txt"]]) == nil, "Python runs that one")
    }

    @Test("What isn't a plug-in says so")
    func noPlugin() throws {
        defer { remove() }
        #expect(throws: Plugin.Problem.self) { try Plugin(folder: folder) }
        for text in ["", "[]", "{"] {
            #expect(throws: Plugin.Problem("plugin.json isn't valid JSON, or not one object in braces")) {
                try read(text: Data(text.utf8))
            }
        }
    }
}
