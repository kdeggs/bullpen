import Foundation

/// Where Bullpen keeps its own files. `BULLPEN_HOME` names another folder, which makes a second, separate Bullpen.
public struct BullpenHome: Hashable, Sendable {
    public let folder: URL
    /// Whether this is the usual one.
    public let isUsual: Bool

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let path = environment["BULLPEN_HOME"], !path.isEmpty {
            folder = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
            isUsual = false
        } else {
            folder = URL.applicationSupportDirectory.appending(path: "Bullpen", directoryHint: .isDirectory)
            isUsual = true
        }
    }

    public var path: String { Self.path(folder) }
    public var socket: String { Self.path(folder.appending(path: "bullpend.sock")) }
    /// What render programs print, one file for each job.
    public var logs: URL { folder.appending(path: "logs", directoryHint: .isDirectory) }
    public var feedback: URL { folder.appending(path: "feedback", directoryHint: .isDirectory) }
    /// Messages of the service itself.
    public var serviceLog: String { Self.path(folder.appending(path: "service.log")) }

    private static func path(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
