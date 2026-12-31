import BullpenPrograms
import BullpenProtocol
import Darwin
import Foundation
import Testing

@testable import BullpenService

@Suite("Plug-ins on disk", .timeLimit(.minutes(1)))
struct PluginStoreTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private var plugins: URL { root.appending(path: "home/plugins") }

    private func clean() { try? FileManager.default.removeItem(at: root) }
    private func store(_ limits: PluginStore.Limits = .init()) -> PluginStore {
        PluginStore(folder: plugins, limits: limits)
    }

    /// A folder with a plug-in, somewhere outside. Returns its path.
    @discardableResult
    private func make(
        _ place: String, name: String = "Sample", version: String = "1.0", takes: String = "sampler"
    ) throws -> String {
        let folder = root.appending(path: place)
        try FileManager.default.createDirectory(
            at: folder.appending(path: "lib"), withIntermediateDirectories: true)
        try Data(
            #"{"format": 1, "name": "\#(name)", "version": "\#(version)", "programs": ["\#(takes)"], "driver": ["./driver"]}"#
                .utf8
        ).write(to: folder.appending(path: "plugin.json"))
        for (file, mode) in [("driver", 0o700), ("lib/notes.txt", 0o400)] {
            let path = folder.appending(path: file)
            try? FileManager.default.removeItem(at: path)
            try Data(version.utf8).write(to: path)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path.path)
        }
        return folder.path
    }

    private func problem(_ work: () async throws -> Any?) async -> String? {
        do {
            _ = try await work()
            return nil
        } catch { return (error as? Problem)?.message ?? "\(error)" }
    }
    private func folders() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: plugins.path).sorted()
    }

    @Test("A plug-in is copied with its subfolders and links, and its driver can still run")
    func add() async throws {
        defer { clean() }
        let source = try make("mine")
        try FileManager.default.createSymbolicLink(
            atPath: source + "/current", withDestinationPath: "lib/notes.txt")
        let store = store()
        let added = try await store.add(source, replacing: false)
        #expect(added.plugin.name == "Sample" && added.replaced == nil)
        try FileManager.default.removeItem(atPath: source)
        let copy = plugins.appending(path: "Sample").path
        #expect(try folders() == ["Sample"])
        #expect(access(copy + "/driver", X_OK) == 0 && access(copy + "/lib/notes.txt", X_OK) != 0)
        #expect(FileManager.default.contents(atPath: copy + "/current") == Data("1.0".utf8))
        #expect(store.plugin(for: ["/opt/Sampler", "x"])?.driven(["s"]) == [copy + "/driver", "s"])
        #expect(try store.remove("SAMPLE")?.name == "Sample")
        #expect(try folders().isEmpty && store.all().isEmpty)
    }

    @Test("Another version takes the place of the one before only when asked, and only if that can be now")
    func replace() async throws {
        defer { clean() }
        let store = store()
        _ = try await store.add(make("one"), replacing: false)
        let newer = try make("two", name: "sample", version: "2.0", takes: "sampler2")
        #expect(try await store.look(at: newer).replaced?.version == "1.0")
        #expect(await problem { try await store.add(newer, replacing: false) }?.contains("--replace") == true)
        #expect(
            await problem {
                try await store.add(newer, replacing: true) { _ in throw Problem(.notPossibleNow, "Not now") }
            } == "Not now")
        #expect(store.all().map(\.version) == ["1.0"])
        #expect(try await store.add(newer, replacing: true).replaced?.version == "1.0")
        #expect(store.all().map(\.version) == ["2.0"])
        #expect(try folders() == ["sample"], "with the capitals of the new one")
        #expect(store.plugin(for: ["sampler"]) == nil && store.plugin(for: ["sampler2"]) != nil)
    }

    @Test("Only what somebody has agreed to is added, also if the folder has changed since")
    func changedSince() async throws {
        defer { clean() }
        let store = store()
        let source = try make("one")
        let shown = try await store.look(at: source).plugin.report
        try make("one", version: "1.1", takes: "other")
        #expect(
            await problem { try await store.add(source, replacing: true, expecting: shown) }?.hasPrefix(
                "The folder has changed since you looked at it. It holds Sample 1.1 now") == true)
        #expect(try folders().isEmpty)
        try make("one")
        #expect(try await store.add(source, replacing: true, expecting: shown).plugin.version == "1.0")
    }

    @Test("Two plug-ins can't take the same program")
    func sameProgram() async throws {
        defer { clean() }
        let store = store()
        _ = try await store.add(make("one"), replacing: false)
        let other = try make("two", name: "Other")
        #expect(
            await problem { try await store.add(other, replacing: true) }?.hasPrefix(
                "The plug-in Sample already handles sampler") == true)
        #expect(try folders() == ["Sample"])
    }

    @Test("What can't be copied whole leaves nothing behind")
    func refused() async throws {
        defer { clean() }
        let store = store(.init(bytes: 2000, files: 6))
        func refuses(_ words: String, _ change: (String) throws -> Void) async throws {
            clean()
            let source = try make("mine")
            try change(source)
            let said = await problem { try await store.add(source, replacing: true) }
            #expect(said?.contains(words) == true, "\(said ?? "nothing")")
            #expect(try folders().isEmpty)
        }
        let files = FileManager.default
        for target in ["/etc/hosts", "../secret", "nowhere", "lib/../../secret"] {
            try await refuses("current is a link that leads out") {
                try Data().write(to: root.appending(path: "secret"))
                try files.createSymbolicLink(atPath: $0 + "/current", withDestinationPath: target)
            }
        }
        try await refuses("up to 6 files") {
            for name in 1...4 { try Data().write(to: URL(filePath: $0 + "/\(name)")) }
        }
        try await refuses("Leave out what the driver doesn't need") {
            try Data(count: 3000).write(to: URL(filePath: $0 + "/large"))
        }
        try await refuses("pipe is no file") { #expect(mkfifo($0 + "/pipe", 0o600) == 0) }
        try await refuses("secret can't be copied") {
            try Data().write(to: URL(filePath: $0 + "/secret"))
            chmod($0 + "/secret", 0)
        }
    }

    @Test("Only a folder outside of Bullpen's own can be added")
    func places() async throws {
        defer { clean() }
        let store = store()
        _ = try await store.add(make("mine"), replacing: false)
        let own = plugins.appending(path: "Sample").path
        for (path, words) in [
            ("mine", "absolute folder paths"), ("/no/such", "can't be opened"),
            (own + "/driver", "isn't a folder"),
            (own, "outside of the one"), (root.path, "no plugin.json"),
        ] {
            let said = await problem { try await store.add(path, replacing: true) }
            #expect(said?.contains(words) == true, "\(said ?? "nothing")")
        }
        // The home could be inside of a plug-in's own folder.
        try make("")
        #expect(
            await problem { try await store.add(root.path, replacing: true) }?.contains("outside") == true)
        #expect(await problem { try store.remove("../mine") } == "There is no plug-in \"../mine\"")
    }

    @Test("A plug-in that can't be read any more says why, and can be replaced or removed")
    func damaged() async throws {
        defer { clean() }
        let store = store()
        let source = try make("mine")
        _ = try await store.add(source, replacing: false)
        let file = plugins.appending(path: "Sample/plugin.json")
        try Data("{}".utf8).write(to: file)
        #expect(store.all().isEmpty)
        let why = #expect(throws: NotThere.self) { try store.plugin(named: "Sample") }
        #expect(why?.sentence.contains("plugin.json has no format") == true)
        #expect(
            await problem { try await store.add(source, replacing: false) }?.contains("--replace") == true)
        _ = try await store.add(source, replacing: true)
        #expect(store.all().count == 1)
        try Data("{}".utf8).write(to: file)
        _ = try store.remove("sample")
        #expect(try folders().isEmpty)
    }

    @Test("What a service left in the middle goes when the next one starts")
    func leftOver() async throws {
        defer { clean() }
        _ = try await store().add(make("mine"), replacing: false)
        try make("home/plugins/.passing-1")
        #expect(store().all().count == 1)
        #expect(try folders() == ["Sample"])
    }
}
