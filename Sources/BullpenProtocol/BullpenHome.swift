import Foundation

/// Where Bullpen keeps its own files. `BULLPEN_HOME` names another folder, which makes a second, separate Bullpen.
public struct BullpenHome: Hashable, Sendable {
    public let folder: URL
    /// Whether this is the usual one.
    public let isUsual: Bool

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let path = environment["BULLPEN_HOME"], !path.isEmpty {
            folder = Self.oneSpelling(URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL)
            isUsual = false
        } else {
            folder = URL.applicationSupportDirectory.appending(path: "Bullpen", directoryHint: .isDirectory)
            isUsual = true
        }
    }

    /// macOS shortens `/private/tmp` to `/tmp` only for a folder that exists. The service is named after the path, so it
    /// has to be the same before and after.
    private static func oneSpelling(_ folder: URL) -> URL {
        let path = folder.path(percentEncoded: false)
        guard ["/private/tmp/", "/private/var/"].contains(where: path.hasPrefix) else { return folder }
        return URL(filePath: String(path.dropFirst("/private".count)), directoryHint: .isDirectory)
    }

    public var path: String { Self.path(folder) }
    public var socket: String { Self.path(folder.appending(path: "bullpend.sock")) }
    /// What render programs print, one file for each job.
    public var logs: URL { folder.appending(path: "logs", directoryHint: .isDirectory) }
    /// How scenes show their light, for frames that hold no view.
    public var looks: URL { folder.appending(path: "looks", directoryHint: .isDirectory) }
    /// Small copies of the images that scripts have named for their jobs.
    public var images: URL { folder.appending(path: "images", directoryHint: .isDirectory) }
    /// One folder for each plug-in, copied from where its owner has it.
    public var plugins: URL { folder.appending(path: "plugins", directoryHint: .isDirectory) }
    public var feedback: URL { folder.appending(path: "feedback", directoryHint: .isDirectory) }
    /// Which files `bullpen watch` has read and found whole.
    public var wholeFiles: URL { folder.appending(path: "whole-files.json") }
    /// What GitHub said about new versions, and how far an update is.
    public var updates: URL { folder.appending(path: "updates", directoryHint: .isDirectory) }
    /// The service itself, and the version before with a copy of the queue while a new one is tried.
    public var versions: URL { folder.appending(path: "service", directoryHint: .isDirectory) }
    /// What launchd is told about the service, until it is whole.
    public var unfinishedAgent: String { Self.path(folder.appending(path: "service.plist")) }
    /// Messages of the service itself.
    public var serviceLog: String { Self.path(folder.appending(path: "service.log")) }

    private static func path(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
