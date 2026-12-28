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
