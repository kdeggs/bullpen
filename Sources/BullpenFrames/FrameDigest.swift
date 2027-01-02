import CryptoKit
import Foundation

/// Identifies the files of one frame by their names and contents, so a file that only has the same name isn't taken for
/// it.
public enum FrameDigest {
    /// Reads every file from beginning to end. `files` are paths relative to `folder`.
    public static func of(_ files: [String], in folder: URL) throws(FrameProblem) -> String {
        var whole = SHA256()
        for name in files.sorted() {
            var hash = SHA256()
            do throws(Damage) {
                let file = try FileBytes(path: folder.appending(path: name).plainPath, followingLinks: false)
                try file.forEachPiece(in: 0..<file.size) { hash.update(bufferPointer: $0) }
                guard file.isUnchanged() else { throw .changing }
            } catch {
                throw FrameProblem(file: name, damage: error)
            }
            // A path can't contain a zero byte, so two different lists never look the same.
            whole.update(data: Data("\(name)\0".utf8) + Data(hash.finalize()))
        }
        return whole.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// When each file of a frame was saved, and how large it is.
///
/// Another program that saves the very same picture does so at another moment. Moving a file changes neither.
public enum FrameStamp {
    /// Whether none of the files is there. A folder that can't be opened may still have them.
    public static func areGone(_ files: [String], in folder: URL) -> Bool {
        files.allSatisfy {
            var info = stat()
            return lstat(folder.appending(path: $0).plainPath, &info) != 0
                && [ENOENT, ENOTDIR].contains(errno)
        }
    }

    /// `nil` if a file can't be looked at. `files` are paths relative to `folder`.
    public static func of(_ files: [String], in folder: URL) -> String? {
        var stamps: [String] = []
        for name in files.sorted() {
            guard let stamp = FileBytes.Stamp(path: folder.appending(path: name).plainPath) else {
                return nil
            }
            stamps.append("\(stamp.modified):\(stamp.size)")
        }
        return stamps.isEmpty ? nil : stamps.joined(separator: " ")
    }

    /// What a stamp says about one of its files.
    public static func parts(_ stamp: String?, of file: String, among files: [String]) -> (
        bytes: Int64, savedAt: Date
    )? {
        guard let parts = stamp?.split(separator: " "), parts.count == files.count,
            let place = files.sorted().firstIndex(of: file)
        else { return nil }
        let numbers = parts[place].split(separator: ":").compactMap { Int64($0) }
        guard numbers.count == 2 else { return nil }
        return (numbers[1], Date(timeIntervalSince1970: Double(numbers[0]) / 1e9))
    }
}
