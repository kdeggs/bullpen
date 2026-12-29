import Foundation

/// The Mac app as `make install` puts it, and what macOS keeps for it.
///
/// A small file beside the programs says where it is, so that uninstalling removes that one and no other.
public struct InstalledApp: Sendable {
    public static let identifier = "dev.bullpen.app"

    private struct Place {
        var app: URL
        /// Whether the folder around it was made for it.
        var hasOwnFolder: Bool
    }
    /// Where it is, and where it was if an install that moves it was interrupted.
    private let places: [Place]
    private let record: URL

    public init(programs: InstalledPrograms) {
        record = programs.prefix.appending(path: "libexec/bullpen/app")
        let lines = ((try? String(contentsOf: record, encoding: .utf8)) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        places = stride(from: 0, to: 4, by: 2).compactMap { start in
            guard lines.indices.contains(start), lines[start].hasPrefix("/") else { return nil }
            return Place(
                app: URL(filePath: lines[start], directoryHint: .isDirectory),
                hasOwnFolder: lines.indices.contains(start + 1) && lines[start + 1] == "new folder")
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
        for place in places {
            // Something else may be there by now.
            if Self.isBullpen(place.app) { try FileManager.default.removeItem(at: place.app) }
            let folder = place.app.deletingLastPathComponent()
            // An install that was interrupted leaves these.
            for name in ["new", "old"] {
                try Self.delete(folder.appending(path: ".\(Self.identifier).\(name)"))
            }
            guard place.hasOwnFolder else { continue }
            // The Finder leaves this in every folder that somebody opened.
            let path = folder.path(percentEncoded: false)
            if try FileManager.default.fileExists(atPath: path)
                && FileManager.default.contentsOfDirectory(atPath: path) == [".DS_Store"]
            {
                try Self.delete(folder.appending(path: ".DS_Store"))
            }
            // Does nothing to a folder with something in it.
            rmdir(path)
        }
        for name in ["app.record", "app.sign"] {
            try Self.delete(record.deletingLastPathComponent().appending(path: name))
        }
        try Self.delete(record)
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
