import Darwin
import Foundation

/// The `.bullpen` folder inside an output folder.
///
/// It is on the same drive as the output, because only then can a file move there in one step.
struct HiddenFolder: Sendable {
    static let name = ".bullpen"

    let output: URL
    var root: URL { output.appending(path: Self.name, directoryHint: .isDirectory) }
    /// One folder for each frame that is being rendered.
    var staging: URL { root.appending(path: "staging", directoryHint: .isDirectory) }
    /// One folder for each time a frame was replaced.
    var replaced: URL { root.appending(path: "replaced", directoryHint: .isDirectory) }
    /// One record for each move that has started and not ended.
    var moving: URL { root.appending(path: "moving", directoryHint: .isDirectory) }

    func record(_ id: String) -> URL { moving.appending(path: id + ".json") }

    func make(with moves: FileMoves) throws {
        for folder in [root, staging, replaced, moving] { try moves.makeFolder(folder, isOwn: true) }
    }

    /// Only one move at a time in an output folder. The lock ends with the program, even if it crashes.
    func withLock<Result>(_ work: () throws -> Result) throws -> Result {
        let path = root.appending(path: "lock").plainPath
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard descriptor >= 0 else { throw PlacementProblem.system(file: "lock", code: errno) }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            // A network drive without locks still works for one Mac, where the service is the only one that moves files.
            guard errno == EINTR else { break }
        }
        return try work()
    }

    /// A name for a folder of its own: no path, not hidden and not too long.
    static func isUsable(id: String, atMost length: Int = 220) -> Bool {
        !id.isEmpty && !id.hasPrefix(".") && id.utf8.count <= length
            && !id.unicodeScalars.contains { $0 == "/" || $0 == ":" || $0.value < 32 || $0.value == 127 }
    }

    /// A path that stays inside the output folder and outside `.bullpen`.
    static func isUsable(file: String) -> Bool {
        let parts = file.split(separator: "/", omittingEmptySubsequences: false)
        return !file.unicodeScalars.contains { $0.value == 0 }
            && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
            && parts.first?.lowercased() != name
    }
}

/// What a move is going to do, on disk before it starts. After a crash it says how to go on.
struct MoveRecord: Codable, Hashable, Sendable {
    struct File: Codable, Hashable, Sendable {
        /// The path relative to the output folder.
        var name: String
        /// Identifies the new file wherever it is. `nil` takes the current file away without a new one.
        var inode: UInt64?
    }

    static let currentVersion = 1

    var version = currentVersion
    var id: String
    var date: Date
    /// Where the new files wait, relative to `.bullpen`.
    var source: String
    /// The folder in `replaced` for files that make room. Without one, existing files are never touched.
    var keep: String?
    var files: [File]
    var canMoveExclusively: Bool
    var canSwap: Bool

    /// The record may come from another Mac or be damaged, so nothing in it is trusted.
    var isUsable: Bool {
        let parts = source.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return version == Self.currentVersion && HiddenFolder.isUsable(id: id)
            && parts.count == 2 && ["staging", "replaced"].contains(parts[0])
            && HiddenFolder.isUsable(id: parts[1])
            && keep.map { HiddenFolder.isUsable(id: $0) } ?? true
            && files.allSatisfy { HiddenFolder.isUsable(file: $0.name) }
    }

    static func read(_ url: URL) -> MoveRecord? {
        guard let data = try? Data(contentsOf: url),
            let record = try? JSONDecoder().decode(MoveRecord.self, from: data), record.isUsable
        else { return nil }
        return record
    }
}
