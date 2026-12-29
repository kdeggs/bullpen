import CryptoKit
import Darwin
import Foundation

/// Copies the files of one frame to a second folder, and reads every copy back before it counts.
///
/// A file that is there already is only replaced if it is an earlier copy of the same frame. Anything else stays, and the
/// problem says so.
public struct FrameCopy: Sendable {
    public enum Problem: Error, Hashable, Sendable, CustomStringConvertible {
        case sameFolder
        /// Something that isn't a copy of this frame.
        case inTheWay(String)
        /// The frame isn't the one any more that was rendered.
        case changed(String)
        /// What was read back differs from what was written.
        case damaged(String)
        /// The frame itself can't be read.
        case unreadable(String)
        /// Something about the folder or its drive, so other frames can't be copied either.
        case system(String)

        public var description: String {
            switch self {
            case .sameFolder: "Copies can't go into the output folder itself"
            case .inTheWay(let file): "Another file named \(file) is in the folder for copies already"
            case .changed(let file): "\(file) has changed since it was rendered, so it wasn't copied"
            case .damaged(let file): "The copy of \(file) didn't match when it was read back"
            case .unreadable(let words): words
            case .system(let words): words
            }
        }
    }

    private let source: URL
    private let target: URL
    var moves = FileMoves()

    public init(from source: URL, to target: URL) {
        self.source = source
        self.target = target
    }

    /// What is in the folder for copies now.
    public struct Copied: Hashable, Sendable {
        /// Identifies the whole frame, like the digest of the frame itself.
        public var digest: String
        /// Identifies the contents of each file, by its name.
        public var files: [String: String]
        public init(digest: String, files: [String: String]) {
            self.digest = digest
            self.files = files
        }
    }

    /// - Parameters:
    ///   - files: Paths relative to the source folder.
    ///   - digest: What the files had when they were rendered, if it is known.
    ///   - earlier: The contents of the copies made before, by file.
    public func copy(_ files: [String], digest: String?, earlier: [String: String] = [:]) throws(Problem)
        -> Copied
    {
        do {
            guard source.resolvingSymlinksInPath().plainPath != target.resolvingSymlinksInPath().plainPath
            else {
                throw Problem.sameFolder
            }
            // Then every frame would be missing, and that is one problem and not thousands.
            guard try moves.look(source.resolvingSymlinksInPath())?.isFolder == true else {
                throw Problem.system("The output folder \(source.lastPathComponent) isn't there")
            }
            let now = try FrameDigest.of(files, in: source)
            if let digest, digest != now { throw Problem.changed(files.first ?? "The frame") }
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            var contents: [String: String] = [:]
            var due: [(file: String, replaces: Bool)] = []
            // File by file, because an earlier try can have ended between two of them.
            for file in files {
                let own = try Self.contents(of: source.appending(path: file))
                contents[file] = own
                let place = target.appending(path: file)
                guard let found = try moves.look(place) else {
                    due.append((file, false))
                    continue
                }
                let there = found.isFile ? try Self.contents(of: place) : nil
                if there == own { continue }
                guard let there, there == earlier[file] else { throw Problem.inTheWay(file) }
                due.append((file, true))
            }
            let copied = Copied(digest: now, files: contents)
            guard !due.isEmpty else { return copied }
            var parts: [(part: URL, place: URL, replaces: Bool)] = []
            // Whatever stops it halfway, no half file stays.
            defer { for one in parts { unlink(one.part.plainPath) } }
            for (file, replaces) in due {
                let place = target.appending(path: file)
                let folder = place.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let part = folder.appending(path: ".\(place.lastPathComponent).bullpen-copy")
                parts.append((part, place, replaces))
                try moves.remove(part)
                // Not what else belongs to a file: a locked one couldn't be moved, and extra attributes would become files
                // of their own on some drives.
                let how = copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
                guard copyfile(source.appending(path: file).plainPath, part.plainPath, nil, how) == 0 else {
                    throw moves.failure(place)
                }
                let dates = try FileManager.default.attributesOfItem(
                    atPath: source.appending(path: file).plainPath)
                if let saved = dates[.modificationDate] {
                    try? FileManager.default.setAttributes(
                        [.modificationDate: saved], ofItemAtPath: part.plainPath)
                }
                try moves.flush(part)
                guard try Self.contents(of: part) == contents[file] else { throw Problem.damaged(file) }
            }
            for one in parts {
                if one.replaces {
                    try moves.moveOver(one.part, to: one.place)
                } else {
                    try moveInto(one.part, one.place)
                }
            }
            for folder in Set(parts.map { $0.place.deletingLastPathComponent() }) { try moves.flush(folder) }
            guard try FrameDigest.of(files, in: target) == now else { throw Problem.damaged(files[0]) }
            return copied
        } catch let problem as Problem {
            throw problem
        } catch let problem as FrameProblem {
            throw .unreadable("\(problem)")
        } catch let problem as PlacementProblem {
            throw .system(problem.description)
        } catch { throw .system(error.localizedDescription) }
    }

    /// Never over a file that came in between.
    private func moveInto(_ part: URL, _ place: URL) throws {
        let isMoved: Bool
        do {
            isMoved = try moves.move(part, to: place, exclusive: true, claimed: false)
        } catch PlacementProblem.system(_, let code)
            where [ENOTSUP, EOPNOTSUPP, EINVAL, ENOSYS].contains(code)
        {
            isMoved = try moves.move(part, to: place, exclusive: false, claimed: false)
        }
        guard isMoved else { throw Problem.inTheWay(place.lastPathComponent) }
    }

    private static func contents(of file: URL) throws -> String {
        var hash = SHA256()
        do throws(Damage) {
            let bytes = try FileBytes(path: file.plainPath, followingLinks: false)
            try bytes.forEachPiece(in: 0..<bytes.size) { hash.update(bufferPointer: $0) }
        } catch { throw FrameProblem(file: file.lastPathComponent, damage: error) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
