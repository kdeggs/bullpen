import Foundation

/// Which files `bullpen watch` has read and found whole, so that the next call doesn't read them again.
///
/// It only saves time. If the file can't be read or written, frames are read as if nobody had watched them before.
struct WholeFiles {
    /// What each file was like when it was read, by its name.
    typealias States = [String: String]

    private struct Contents: Codable {
        var check: Int
        var folders: [String: Folder]
    }
    struct Folder: Codable {
        var watched: Date
        var files: States
    }

    /// Folders that nobody has watched for this long are dropped.
    static let longest: Double = 30 * 24 * 3600
    /// For all folders together. The ones that were watched last come first.
    static let most = 50_000
    /// Raise it when `FrameFile.read` finds damage that it didn't find before. Every frame is then read again.
    static let check = 1

    let file: URL

    /// Differs as soon as a file was saved again or replaced.
    static func state(of info: stat) -> String {
        "\(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(info.st_ino)"
    }

    func folders() -> [String: Folder] {
        guard let data = try? Data(contentsOf: file),
            let contents = try? JSONDecoder().decode(Contents.self, from: data), contents.check == Self.check
        else { return [:] }
        return contents.folders
    }

    /// Adds what was read to what other calls have noted. Two at the same moment can lose what one of them has read, but the
    /// file is always whole. It isn't written if the folder that it belongs in doesn't exist.
    ///
    /// - Parameter names: The files that are in the folder. Others are forgotten.
    func keep(_ files: States, of folder: String, with names: Set<String>, now: Date) {
        var folders = folders()
        let noted = (folders[folder]?.files ?? [:]).filter { names.contains($0.key) }
        let files = noted.merging(files) { $1 }
        folders[folder] = files.isEmpty ? nil : Folder(watched: now, files: files)
        var room = Self.most
        var kept: [String: Folder] = [:]
        for (path, var one) in folders.sorted(by: { $0.value.watched > $1.value.watched })
        where room > 0 && abs(now.timeIntervalSince(one.watched)) < Self.longest {
            if one.files.count > room {
                one.files = Dictionary(uniqueKeysWithValues: one.files.prefix(room).map { ($0, $1) })
            }
            room -= one.files.count
            kept[path] = one
        }
        try? JSONEncoder().encode(Contents(check: Self.check, folders: kept)).write(
            to: file, options: .atomic)
    }
}
