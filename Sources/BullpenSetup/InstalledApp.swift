import Foundation

/// The Mac app as `make install` puts it, and what macOS keeps for it.
///
/// A small file beside the programs says where it is, so that uninstalling removes that one and no other.
public struct InstalledApp: Sendable {
    public static let identifier = "dev.bullpen.app"

    /// Nil if it was never installed, or somebody deleted it.
    public let app: URL?
    /// Where it was put.
    private let place: URL?
    /// Whether the folder around it was made for it.
    private let hasOwnFolder: Bool
    private let record: URL

    public init(programs: InstalledPrograms) {
        record = programs.prefix.appending(path: "libexec/bullpen/app")
        let lines = ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n")
        hasOwnFolder = lines.dropFirst().first == "new folder"
        place = lines.first.map { URL(filePath: String($0), directoryHint: .isDirectory) }
        // Something else may be there by now.
        app = place.flatMap { Self.identifier(of: $0) == Self.identifier ? $0 : nil }
    }

    private static func identifier(of app: URL) -> String? {
        let info = app.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: info) else { return nil }
        let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        return entries?["CFBundleIdentifier"] as? String
    }

    /// Deletes the app. It must not run any more, or it would write its settings again.
    public func remove() throws {
        if let app { try FileManager.default.removeItem(at: app) }
        // Also after somebody deleted the app. Does nothing to a folder with something in it.
        if hasOwnFolder, let place { rmdir(place.deletingLastPathComponent().path(percentEncoded: false)) }
        // An install that was interrupted leaves these.
        for name in ["Bullpen.app.new", "Bullpen.app.old", "app.record", "app.sign"] {
            try Self.delete(record.deletingLastPathComponent().appending(path: name))
        }
        try Self.delete(record)
    }

    /// Deletes its settings and what macOS keeps for it, also for an app that ran from a build folder.
    public static func removeSettings(library: URL = .libraryDirectory) throws {
        // A service of macOS holds the settings, and would write a deleted file again.
        if library == .libraryDirectory { UserDefaults.standard.removePersistentDomain(forName: identifier) }
        for path in [
            "Preferences/\(identifier).plist", "Saved Application State/\(identifier).savedState",
            "Caches/\(identifier)", "HTTPStorages/\(identifier)",
        ] { try delete(library.appending(path: path)) }
    }

    private static func delete(_ file: URL) throws {
        let path = file.path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
    }
}
