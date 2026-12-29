import Foundation

/// The Mac app as `make install` puts it, and what macOS keeps for it.
///
/// A small file beside the programs says where it is, so that uninstalling removes that one and no other.
public struct InstalledApp: Sendable {
    public static let identifier = "dev.bullpen.app"

    /// Where it was put.
    private let app: URL?
    /// Whether the folder around it was made for it.
    private let hasOwnFolder: Bool
    private let record: URL

    public init(programs: InstalledPrograms) {
        record = programs.prefix.appending(path: "libexec/bullpen/app")
        let lines = ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n")
        hasOwnFolder = lines.dropFirst().first == "new folder"
        app = lines.first.flatMap {
            $0.hasPrefix("/") ? URL(filePath: String($0), directoryHint: .isDirectory) : nil
        }
    }

    private static func isBullpen(_ app: URL) -> Bool {
        let info = app.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: info) else { return false }
        let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        return entries?["CFBundleIdentifier"] as? String == identifier
    }

    /// Deletes the app. It must not run any more, or it would write its settings again.
    public func remove() throws {
        if let app {
            let folder = app.deletingLastPathComponent()
            let old = folder.appending(path: ".\(Self.identifier).old")
            // An install that was interrupted leaves these.
            for file in [folder.appending(path: ".\(Self.identifier).new"), old] { try Self.delete(file) }
            // Something else may be there by now. A new name first, because half an app can't be told from another one.
            if Self.isBullpen(app) {
                try FileManager.default.moveItem(at: app, to: old)
                try Self.delete(old)
            }
            if hasOwnFolder { try Self.deleteIfEmpty(folder) }
        }
        for name in ["app.record", "app.sign"] {
            try Self.delete(record.deletingLastPathComponent().appending(path: name))
        }
        try Self.delete(record)
    }

    private static func deleteIfEmpty(_ folder: URL) throws {
        let path = folder.path(percentEncoded: false)
        // The Finder leaves this in every folder that somebody opened.
        if try FileManager.default.fileExists(atPath: path)
            && FileManager.default.contentsOfDirectory(atPath: path) == [".DS_Store"]
        {
            try delete(folder.appending(path: ".DS_Store"))
        }
        // Does nothing to a folder with something in it.
        rmdir(path)
    }

    /// Deletes its settings and what macOS keeps for it, also for an app that ran from a build folder.
    ///
    /// macOS writes settings a few seconds after an app has changed them, so the file can come back. Asking macOS to
    /// forget them is such a change, too.
    public static func removeSettings(
        library: URL = .libraryDirectory, watching time: Duration = .seconds(5)
    ) async throws {
        let settings = library.appending(path: "Preferences/\(identifier).plist")
        let hadSettings = FileManager.default.fileExists(atPath: settings.path(percentEncoded: false))
        for path in [
            "Saved Application State/\(identifier).savedState", "Caches/\(identifier)",
            "HTTPStorages/\(identifier)",
        ] { try delete(library.appending(path: path)) }
        try delete(settings)
        guard hadSettings else { return }
        let end = ContinuousClock.now + time
        while ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(200))
            try delete(settings)
        }
    }

    private static func delete(_ file: URL) throws {
        let path = file.path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
    }
}
