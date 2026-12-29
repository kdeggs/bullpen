import Darwin
import Foundation

/// The files of one frame that made room for new ones. They are kept until someone deletes them.
public struct ReplacedFrames: Hashable, Sendable {
    /// The name of its folder in `.bullpen/replaced`.
    public var name: String
    /// The name of the frame, as given to `FramePlacer.place`.
    public var id: String
    /// When the files were replaced.
    public var date: Date
    /// Paths relative to the output folder they came from.
    public var files: [String]
    public var byteCount: Int64

    static let recordName = ".record.json"

    /// Reads one folder. Folders without a readable record or without files don't count as replaced frames.
    init?(named name: String, in hidden: HiddenFolder, with moves: FileMoves) throws {
        let folder = hidden.replaced.appending(path: name, directoryHint: .isDirectory)
        guard try moves.look(folder)?.isFolder == true,
            let record = MoveRecord.read(folder.appending(path: Self.recordName))
        else { return nil }
        let files = try moves.files(under: folder).filter { $0 != Self.recordName }
        guard !files.isEmpty else { return nil }
        self.name = name
        id = record.id
        date = record.date
        self.files = files
        byteCount = try files.reduce(0) { $0 + (try moves.look(folder.appending(path: $1))?.size ?? 0) }
    }

    /// One of them. `nil` if somebody has taken it away.
    public static func read(_ name: String, in output: URL) throws -> ReplacedFrames? {
        guard HiddenFolder.isUsable(id: name) else { return nil }
        return try ReplacedFrames(named: name, in: HiddenFolder(output: output), with: FileMoves())
    }

    /// All replaced frames of an output folder, oldest first.
    public static func all(in output: URL) throws -> [ReplacedFrames] {
        let hidden = HiddenFolder(output: output)
        let moves = FileMoves()
        return try moves.names(in: hidden.replaced)
            .filter { HiddenFolder.isUsable(id: $0) }
            .compactMap { try ReplacedFrames(named: $0, in: hidden, with: moves) }
            .sorted { ($0.date, $0.name) < ($1.date, $1.name) }
    }

    /// The replaced frames that have been kept for longer than `age`, in seconds. It deletes nothing.
    public static func expired(
        in output: URL, olderThan age: TimeInterval, now: Date
    ) throws -> [ReplacedFrames] {
        try all(in: output).filter { now.timeIntervalSince($0.date) > age }
    }

    /// Deletes one replaced frame for good.
    ///
    /// `name` must be a folder directly inside `.bullpen/replaced`. Paths and symbolic links are refused, and so is a
    /// folder that an unfinished move still needs.
    public static func delete(_ name: String, in output: URL) throws {
        let hidden = HiddenFolder(output: output)
        let moves = FileMoves()
        _ = try folder(name, in: hidden, with: moves)
        try hidden.withLock {
            let folder = try folder(name, in: hidden, with: moves)
            try checkMoves(need: name, in: hidden, with: moves)
            // The record goes last, so that a deletion that was cut off is still listed and can be repeated.
            for name in try moves.names(in: folder) where name != recordName {
                try moves.delete(folder.appending(path: name))
            }
            try moves.delete(folder)
        }
    }

    /// Whether an unfinished move may still need these files. Then they have to stay where they are.
    public static func isNeeded(_ frames: ReplacedFrames, in output: URL) throws -> Bool {
        do {
            try checkMoves(need: frames.name, in: HiddenFolder(output: output), with: FileMoves())
            return false
        } catch is PlacementProblem { return true }
    }

    /// Where the files of a replaced frame are.
    public static func folder(of frames: ReplacedFrames, in output: URL) -> URL {
        HiddenFolder(output: output).replaced.appending(path: frames.name, directoryHint: .isDirectory)
    }

    private static func checkMoves(need name: String, in hidden: HiddenFolder, with moves: FileMoves) throws {
        for record in try moves.names(in: hidden.moving) where record.hasSuffix(".json") {
            guard let record = MoveRecord.read(hidden.moving.appending(path: record)) else {
                throw PlacementProblem.unknownRecord(record)
            }
            guard record.keep != name, record.source != "replaced/\(name)" else {
                throw PlacementProblem.interrupted(record.id)
            }
        }
    }

    /// The folder with this name, if every step of the way to it is a real folder.
    static func folder(_ name: String, in hidden: HiddenFolder, with moves: FileMoves) throws -> URL {
        guard HiddenFolder.isUsable(id: name) else { throw PlacementProblem.badName(name) }
        let folder = hidden.replaced.appending(path: name, directoryHint: .isDirectory)
        for step in [hidden.root, hidden.replaced, folder] {
            guard let found = try moves.look(step) else {
                throw PlacementProblem.system(file: step.lastPathComponent, code: ENOENT)
            }
            guard found.isFolder else { throw PlacementProblem.inTheWay(step.lastPathComponent) }
        }
        return folder
    }
}
