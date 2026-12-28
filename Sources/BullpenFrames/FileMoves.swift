import Darwin
import Foundation

extension URL {
    /// The path without a slash at its end. With one, macOS would follow a symbolic link in the last place.
    var plainPath: String {
        let path = path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// The few changes to files that placing needs, each one step that happens or doesn't.
struct FileMoves: Sendable {
    /// What the file system can do. APFS can do both. Mac OS Extended can't swap, and exFAT can do neither.
    struct Abilities: Hashable, Sendable {
        /// Moving a file only if the new name is free.
        var exclusive: Bool
        /// Exchanging two files, so that both names always exist.
        var swap: Bool

        static let all = Abilities(exclusive: true, swap: true)
    }

    /// Tests lower this to run the ways used on other file systems.
    var allowed = Abilities.all
    /// Runs before every change. Tests throw from here to stop at exactly that point.
    var beforeStep: @Sendable (String) throws -> Void = { _ in }

    /// Tests that stop at hundreds of points save the wait. They can't cut the power either way.
    var waitsForDisk = true

    struct Found: Hashable {
        var inode: UInt64
        var size: Int64
        var isFile: Bool
        var isFolder: Bool
    }

    /// Looks without following symbolic links. `nil` means that nothing is there.
    func look(_ url: URL) throws -> Found? {
        var info = stat()
        guard lstat(url.plainPath, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw failure(url)
        }
        let type = info.st_mode & S_IFMT
        return Found(
            inode: info.st_ino, size: info.st_size, isFile: type == S_IFREG, isFolder: type == S_IFDIR)
    }

    /// Tries both kinds of move on two small files. What a file system claims about itself isn't always true.
    func abilities(in folder: URL) throws -> Abilities {
        let names = (0..<3).map { _ in folder.appending(path: Self.probePrefix + UUID().uuidString) }
        defer { for name in names { unlink(name.plainPath) } }
        // The names of these files mean nothing to a person, so problems name the output folder.
        let output = folder.deletingLastPathComponent()
        for name in names[..<2] {
            do { try write(Data([1]), to: name) } catch PlacementProblem.system(_, let code) {
                throw PlacementProblem.system(file: output.lastPathComponent, code: code)
            }
        }

        func attempt(_ from: URL, _ to: URL, _ flag: Int32) throws -> Bool {
            if rename(from, to, flag) { return true }
            guard Self.isUnsupported(errno) else { throw failure(output) }
            return false
        }
        // On a network drive the file numbers may change with a swap, and recovery needs them.
        var info = statfs()
        let isLocal =
            statfs(folder.plainPath, &info) == 0 && info.f_flags & UInt32(MNT_LOCAL) != 0
        let swap = try allowed.swap && isLocal && attempt(names[0], names[1], RENAME_SWAP)
        let exclusive = try allowed.exclusive && attempt(names[0], names[2], RENAME_EXCL)
        return Abilities(exclusive: exclusive, swap: swap && exclusive)
    }

    static let probePrefix = ".probe-"

    private static func isUnsupported(_ code: Int32) -> Bool {
        [ENOTSUP, EOPNOTSUPP, EINVAL, ENOSYS].contains(code)
    }

    private func rename(_ from: URL, _ to: URL, _ flag: Int32) -> Bool {
        renamex_np(from.plainPath, to.plainPath, UInt32(flag)) == 0
    }

    /// Moves a file to a name that must be free. Returns `false` if it isn't.
    ///
    /// Without support from the file system, an empty file claims the name first, and the move replaces that. A crash in
    /// between leaves the empty file, so `claimed` says that an empty file there may be such a claim.
    func move(_ from: URL, to: URL, exclusive: Bool, claimed: Bool) throws -> Bool {
        try beforeStep(
            "move \(from.lastPathComponent) into \(to.deletingLastPathComponent().lastPathComponent)")
        if exclusive {
            if rename(from, to, RENAME_EXCL) { return true }
            if errno == EEXIST { return false }
            throw failure(to)
        }
        let target = to.plainPath
        let claim = open(target, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o644)
        if claim >= 0 {
            close(claim)
        } else {
            guard errno == EEXIST else { throw failure(to) }
            guard claimed, let found = try look(to), found.isFile, found.size == 0 else { return false }
        }
        try beforeStep("replace the claim on \(to.lastPathComponent)")
        guard Darwin.rename(from.plainPath, target) == 0 else {
            let problem = failure(to)
            unlink(target)
            throw problem
        }
        return true
    }

    func swap(_ first: URL, _ second: URL) throws {
        try beforeStep("swap \(first.lastPathComponent)")
        guard rename(first, second, RENAME_SWAP) else { throw failure(second) }
    }

    /// Replaces the file at `to`, if there is one.
    func moveOver(_ from: URL, to: URL) throws {
        try beforeStep("rename \(from.lastPathComponent)")
        guard Darwin.rename(from.plainPath, to.plainPath) == 0 else {
            throw failure(to)
        }
    }

    func remove(_ url: URL) throws {
        try beforeStep("remove \(url.lastPathComponent)")
        guard unlink(url.plainPath) == 0 || errno == ENOENT else { throw failure(url) }
    }

    /// Removes a folder if nothing is in it.
    func removeIfEmpty(_ folder: URL) throws {
        try beforeStep("remove folder \(folder.lastPathComponent)")
        guard rmdir(folder.plainPath) == 0 || [ENOENT, ENOTEMPTY, EEXIST].contains(errno) else {
            throw failure(folder)
        }
    }

    /// Deletes a file, or a folder with everything in it. Links are deleted, not followed.
    func delete(_ url: URL) throws {
        try beforeStep("delete \(url.lastPathComponent)")
        do { try FileManager.default.removeItem(at: url) } catch {
            let cause = (error as NSError).underlyingErrors.first as NSError?
            let code = cause?.domain == NSPOSIXErrorDomain ? Int32(clamping: cause?.code ?? 0) : EIO
            throw PlacementProblem.system(file: url.lastPathComponent, code: code)
        }
    }

    /// Creates a folder inside one that exists. A symbolic link in its place is refused if `isOwn`, because Bullpen
    /// only moves and deletes inside folders it made.
    func makeFolder(_ url: URL, isOwn: Bool) throws {
        if mkdir(url.plainPath, 0o777) == 0 { return }
        guard errno == EEXIST else { throw failure(url) }
        if isOwn, try look(url)?.isFolder != true {
            throw PlacementProblem.inTheWay(url.lastPathComponent)
        }
    }

    func write(_ data: Data, to url: URL) throws {
        let descriptor = open(
            url.plainPath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o644)
        guard descriptor >= 0 else { throw failure(url) }
        defer { close(descriptor) }
        var done = 0
        while done < data.count {
            let count = data.withUnsafeBytes {
                Darwin.write(descriptor, $0.baseAddress! + done, $0.count - done)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure(url)
            }
            done += count
        }
    }

    /// Waits until a file, or the list of names in a folder, is on the disk itself and not only in its cache.
    func flush(_ url: URL) throws {
        try beforeStep("flush \(url.lastPathComponent)")
        guard waitsForDisk else { return }
        let descriptor = open(url.plainPath, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(url) }
        defer { close(descriptor) }
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        // Some network drives only know the weaker kind.
        guard fsync(descriptor) == 0 || Self.isUnsupported(errno) else { throw failure(url) }
    }

    func failure(_ url: URL) -> PlacementProblem {
        .system(file: url.lastPathComponent, code: errno)
    }

    // MARK: Folders

    /// Files macOS adds on its own, such as Finder settings and extra attributes on exFAT.
    static func isFromMacOS(_ name: String) -> Bool { name == ".DS_Store" || name.hasPrefix("._") }

    /// The names of everything in a folder, or nothing if it doesn't exist. Files that macOS adds are left out, unless
    /// `fromMacOS` asks for only those.
    func names(in folder: URL, fromMacOS: Bool = false) throws -> [String] {
        guard let stream = opendir(folder.plainPath) else {
            if errno == ENOENT || errno == ENOTDIR { return [] }
            throw failure(folder)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw failure(folder) }
                return names.sorted()
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            if name != ".", name != "..", Self.isFromMacOS(name) == fromMacOS { names.append(name) }
        }
    }

    /// Every file under a folder, as paths relative to it.
    func files(under folder: URL, prefix: String = "") throws -> [String] {
        var files: [String] = []
        for name in try names(in: folder) {
            let url = folder.appending(path: name)
            // Leaving it out silently could lose a part of a frame.
            guard let found = try look(url) else { throw failure(url) }
            if found.isFolder {
                files += try self.files(under: url, prefix: prefix + name + "/")
            } else if found.isFile {
                files.append(prefix + name)
            } else {
                throw PlacementProblem.inTheWay(prefix + name)
            }
        }
        return files
    }

    /// Removes a folder and the folders in it, as long as they hold no files.
    func removeEmptyFolders(_ folder: URL) throws {
        guard try look(folder)?.isFolder == true else { return }
        for name in try names(in: folder) where try look(folder.appending(path: name))?.isFolder == true {
            try removeEmptyFolders(folder.appending(path: name))
        }
        if try names(in: folder).isEmpty {
            for name in try names(in: folder, fromMacOS: true) {
                try remove(folder.appending(path: name))
            }
        }
        try removeIfEmpty(folder)
    }
}
