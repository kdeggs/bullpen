import CryptoKit
import Darwin
import Foundation

/// Identifies what a scene or script and its linked files contained at one moment.
public struct SceneVersion: Hashable, Sendable, Codable {
    public struct File: Hashable, Sendable, Codable {
        public var path: String
        /// SHA-256 of the contents.
        public var digest: String
        var inode: UInt64
        var size: Int64
        var modified: Int64
        var changed: Int64
        /// Whether the file had been left alone for a while when it was read.
        var isSettled: Bool
    }

    public struct Unreadable: Hashable, Sendable, Codable {
        public var path: String
        /// The end of a sentence, such as "it is missing".
        public var reason: String
    }

    /// The same for the same contents. It doesn't change when the whole project moves to another folder.
    public var id: String
    public var files: [File]
    /// Files whose contents aren't known. Tell the person, because a change in them can't be noticed.
    public var unreadable: [Unreadable]

    /// Reads the files and works out their version.
    ///
    /// A file is read again only if its size, inode or times have changed since `previous`. A program that changes a file
    /// and restores all of these on purpose isn't noticed.
    ///
    /// - Parameter files: The scene or script first, then the files it uses, in any order. Paths count relative to the
    ///   folder of the first one.
    public static func of(files: [URL], reusing previous: SceneVersion? = nil) -> SceneVersion {
        let known = Dictionary(
            (previous?.files ?? []).map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var found: [File] = []
        var unreadable: [Unreadable] = []
        var seen: Set<String> = []
        for url in files {
            let path = url.absoluteURL.standardized.plainPath
            guard seen.insert(path).inserted else { continue }
            do throws(Damage) {
                found.append(try read(path, known: known[path]))
            } catch {
                unreadable.append(Unreadable(path: path, reason: reason(error)))
            }
        }

        let base = files.first?.absoluteURL.standardized.deletingLastPathComponent().pathComponents ?? []
        let entries =
            found.map { (relative($0.path, to: base), $0.digest) }
            + unreadable.map { (relative($0.path, to: base), "unreadable") }
        var hash = SHA256()
        for (path, digest) in entries.sorted(by: { $0 < $1 }) {
            // A path can't contain a zero byte, so two different lists never look the same.
            hash.update(data: Data("\(path)\0\(digest)\0".utf8))
        }
        return SceneVersion(id: hex(hash.finalize()), files: found, unreadable: unreadable)
    }

    private static func read(_ path: String, known: File?) throws(Damage) -> File {
        // A program may be saving the file at this moment. The second try usually finds it finished.
        for _ in 0..<2 {
            let file = try FileBytes(path: path)
            let stamp = file.opened
            if let known, known.isSettled, known.matches(stamp) { return known }
            var hash = SHA256()
            try file.forEachPiece(in: 0..<file.size) { hash.update(bufferPointer: $0) }
            guard file.isUnchanged() else { continue }
            return File(
                path: path, digest: hex(hash.finalize()), inode: stamp.inode, size: stamp.size,
                modified: stamp.modified, changed: stamp.changed, isSettled: isSettled(stamp))
        }
        throw .changing
    }

    /// Some file systems keep times in steps of up to 2 seconds. A change right after reading could keep the same time.
    private static func isSettled(_ stamp: FileBytes.Stamp) -> Bool {
        var now = timespec()
        clock_gettime(CLOCK_REALTIME, &now)
        let age = Int64(now.tv_sec) * 1_000_000_000 + Int64(now.tv_nsec)
        return max(stamp.modified, stamp.changed) < age - 3_000_000_000
    }

    private static func reason(_ damage: Damage) -> String {
        switch damage {
        case .system(let code): systemReason(code)
        case .broken(let detail): detail
        case .changing, .cutShort: "it is still being written"
        }
    }

    private static func relative(_ path: String, to base: [String]) -> String {
        let parts = URL(filePath: path).pathComponents
        let shared = zip(parts, base).prefix { $0 == $1 }.count
        return (Array(repeating: "..", count: base.count - shared) + parts[shared...]).joined(separator: "/")
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

extension SceneVersion.File {
    fileprivate func matches(_ stamp: FileBytes.Stamp) -> Bool {
        inode == stamp.inode && size == stamp.size && modified == stamp.modified
            && changed == stamp.changed
    }
}
