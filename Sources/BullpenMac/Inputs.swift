import BullpenProtocol
import Darwin
import Foundation

/// Looks at the files that a job reads: when somebody submits it, and again right before it starts.
///
/// A job may wait for hours, and its files can be saved again meanwhile. Nothing here waits for long, because a drive
/// that doesn't answer must not hold up a job.
public enum Inputs {
    private static let patience = Duration.seconds(2)

    /// What was found right before the start.
    public struct Found: Hashable, Sendable {
        /// Files that were saved again, replaced or removed.
        public var changed: [FileChange]
        /// Files that can't be looked at.
        public var unknown: [String]

        public init(changed: [FileChange] = [], unknown: [String] = []) {
            self.changed = changed
            self.unknown = unknown
        }
    }

    private enum Look: Sendable {
        case there(InputFile)
        case gone, notAFile, unknown
    }

    /// The files that a command names, and those that the sender has named. If there are too many, the last ones of the
    /// command are left out.
    ///
    /// - Parameters:
    ///   - directory: Where the command runs.
    ///   - named: Absolute paths. One that isn't there is refused, while a word of the command may be something else.
    ///   - earlier: Those that were named for an earlier job like this one. Some may be gone, and nobody named them now.
    public static func of(
        _ command: [String], in directory: String, named names: [String] = [], earlier: [String] = []
    ) async throws -> [InputFile] {
        let (command, named) = (CommandLineText.files(in: command, from: directory), Set(names))
        guard named.count <= InputFile.most else {
            throw Problem(.badRequest, "A job can have up to \(InputFile.most) input files")
        }
        var known: Set<String> = []
        let files = (command + earlier + names).filter { known.insert($0).inserted }
        let looks = await look(at: files)
        var room = InputFile.most - named.count
        return try files.compactMap { file in
            let look = looks[file] ?? .unknown
            guard named.contains(file) else {
                guard room > 0, case .there(let input) = look else { return nil }
                room -= 1
                return input
            }
            switch look {
            case .there(let input): return input
            case .gone: throw Problem(.badRequest, "There is no file \(file)")
            case .notAFile:
                throw Problem(.badRequest, "\(file) isn't a file. Name each file that the job reads")
            case .unknown: throw Problem(.badRequest, "\(file) can't be read, or its drive doesn't answer")
            }
        }
    }

    /// Which of the files aren't the same any more.
    public static func changes(since before: [InputFile]) async -> Found {
        let looks = await look(at: before.map(\.file))
        var found = Found()
        for input in before {
            switch looks[input.file] ?? .unknown {
            case .there(let now) where now.isSame(as: input): break
            case .there(let now): found.changed.append(FileChange(file: input.file, savedAt: now.modifiedAt))
            case .gone, .notAFile: found.changed.append(FileChange(file: input.file, savedAt: nil))
            case .unknown: found.unknown.append(input.file)
            }
        }
        return found
    }

    /// Each folder by itself, so that one on a drive that doesn't answer holds back nothing about the others.
    private static func look(at files: [String]) async -> [String: Look] {
        let folders = Dictionary(grouping: files) { ($0 as NSString).deletingLastPathComponent }
        return await withTaskGroup(of: [String: Look].self) { group in
            for (folder, files) in folders {
                group.addTask {
                    let found = await DriveWork.shared.run(
                        in: place(of: folder), patience: patience, wait: .init()
                    ) { _ in Dictionary(files.map { ($0, look(at: $0)) }) { first, _ in first } }
                    return (try? found?.get()) ?? [:]
                }
            }
            return await group.reduce(into: [:]) { $0.merge($1) { first, _ in first } }
        }
    }

    /// Apart from other work in the same folder, which may take long.
    static func place(of folder: String) -> String { "Inputs in \(folder)" }

    private static func look(at file: String) -> Look {
        var info = stat()
        guard stat(file, &info) == 0 else { return [ENOENT, ENOTDIR].contains(errno) ? .gone : .unknown }
        guard info.st_mode & S_IFMT == S_IFREG else { return .notAFile }
        let saved = info.st_mtimespec
        return .there(
            InputFile(
                file: file, bytes: info.st_size,
                modifiedAt: Date(timeIntervalSince1970: Double(saved.tv_sec) + Double(saved.tv_nsec) / 1e9),
                inode: info.st_ino))
    }
}
