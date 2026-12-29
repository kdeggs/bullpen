import Foundation
import Testing

@testable import BullpenSetup

@Suite("Removing the app")
final class InstalledAppTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        .resolvingSymlinksInPath()
    deinit { try? FileManager.default.removeItem(at: root) }

    private func write(_ text: String, _ path: String) throws {
        let file = root.appending(path: path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }
    private func install(_ identifier: String = InstalledApp.identifier, record: String = "") throws
        -> InstalledApp
    {
        try write(
            "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>\(identifier)</string></dict></plist>",
            "Applications/Bullpen.app/Contents/Info.plist")
        try write("", "tools/libexec/bullpen/bullpend")
        try write(
            root.appending(path: "Applications/Bullpen.app").path + "\n" + record, "tools/libexec/bullpen/app"
        )
        let programs = try #require(
            InstalledPrograms(service: root.appending(path: "tools/libexec/bullpen/bullpend").path))
        return InstalledApp(programs: programs)
    }
    private var left: [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? []).sorted()
    }

    @Test("The app goes, and the folder only if it was made for it", arguments: ["", "new folder\n"])
    func remove(_ record: String) throws {
        try install(record: record).remove()
        #expect(left.contains("Applications") == record.isEmpty)
        #expect(!left.contains { $0.contains("Bullpen.app") || $0.hasSuffix("bullpen/app") })
        try write("", "Applications/Other.app/Contents/Info.plist")
        try install(record: "new folder\n").remove()
        #expect(left.contains("Applications/Other.app/Contents/Info.plist"))
    }

    @Test("Nothing is left of an install that was interrupted, or of an app that somebody deleted")
    func interrupted() throws {
        _ = try install(record: "new folder\n")
        try FileManager.default.removeItem(at: root.appending(path: "Applications/Bullpen.app"))
        for name in ["app.record", "app.sign"] { try write("", "tools/libexec/bullpen/" + name) }
        // Stopped while it moved from one folder to another.
        try write("", "Applications/.dev.bullpen.app.new/Contents/half")
        try write("", "Applications/.dev.bullpen.app.old/Contents/Info.plist")
        try write("", "Applications/.DS_Store")
        try write("", "Old/.dev.bullpen.app.old/x")
        let (new, old) = (
            root.appending(path: "Applications/Bullpen.app"), root.appending(path: "Old/Bullpen.app")
        )
        try write("\(new.path)\nnew folder\n\(old.path)\nnew folder\n", "tools/libexec/bullpen/app")
        try write(
            "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>dev.bullpen.app</string></dict></plist>",
            "Old/Bullpen.app/Contents/Info.plist")
        let programs = try #require(
            InstalledPrograms(service: root.appending(path: "tools/libexec/bullpen/bullpend").path))
        try InstalledApp(programs: programs).remove()
        try programs.remove()
        #expect(left == ["tools"])
    }

    @Test("Another app in its place stays")
    func other() throws {
        let app = try install("org.example.other")
        try app.remove()
        #expect(left.contains("Applications/Bullpen.app/Contents/Info.plist"))
    }

    @Test("Its settings go, and nobody else's")
    func settings() async throws {
        for path in [
            "Preferences/dev.bullpen.app.plist", "Preferences/dev.bullpen.apple.plist",
            "Saved Application State/dev.bullpen.app.savedState/data",
        ] { try write("", "Library/" + path) }
        let library = root.appending(path: "Library")
        // macOS writes them once more, a while after the app has ended.
        let file = library.appending(path: "Preferences/dev.bullpen.app.plist")
        async let written: Void = {
            try await Task.sleep(for: .milliseconds(500))
            try Data("late".utf8).write(to: file)
        }()
        try await InstalledApp.removeSettings(library: library, watching: .seconds(2))
        try await written
        try await InstalledApp.removeSettings(library: library, watching: .seconds(2))
        #expect(
            left == [
                "Library", "Library/Preferences", "Library/Preferences/dev.bullpen.apple.plist",
                "Library/Saved Application State",
            ])
    }
}
