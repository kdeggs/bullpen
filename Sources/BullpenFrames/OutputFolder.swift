import Darwin
import Foundation

/// What is true about a folder for frames right now.
public struct OutputFolder: Hashable, Sendable {
    /// Where the frames will be, with symbolic links followed.
    public var url: URL
    /// Whether the folder is there already. If not, it can be created.
    public var exists: Bool
    /// Space that can be used right away, without counting what macOS could free up.
    public var freeBytes: Int64
    /// Whether `freeBytes` covers what was asked for. `nil` if nothing was.
    public var hasRoom: Bool?
    public var volume: Volume
    /// macOS deletes files in temporary folders on its own.
    public var isTemporary: Bool
    /// The service that syncs this folder, such as "iCloud Drive". Only services that use the places macOS has for them
    /// can be recognized.
    public var syncedBy: String?

    /// The drive a folder is on.
    public struct Volume: Hashable, Sendable, Codable {
        /// Stays the same when the drive is unplugged and connected again. For a drive without an identifier of its own,
        /// such as most network drives, this is where macOS got it from.
        public var id: String
        public var name: String
        public var isNetwork: Bool
        /// An external drive, a memory card or a disk image.
        public var isRemovable: Bool

        public init(id: String, name: String, isNetwork: Bool, isRemovable: Bool) {
            (self.id, self.name) = (id, name)
            (self.isNetwork, self.isRemovable) = (isNetwork, isRemovable)
        }
    }

    /// Checks a folder before a job writes to it, by creating a small file there and deleting it again.
    ///
    /// **Call this with a time limit, from a program that may be stopped.** macOS may ask the person for permission first,
    /// and a network drive may not answer. The call then waits without an end.
    ///
    /// - Parameters:
    ///   - bytes: The space the job is expected to need.
    ///   - expected: The drive the folder was on when it was chosen. Another drive with the same name is refused.
    public static func check(
        _ url: URL, needing bytes: Int64? = nil, on expected: Volume? = nil
    ) throws(FolderProblem) -> OutputFolder {
        try check(
            url, needing: bytes, on: expected, home: FileManager.default.homeDirectoryForCurrentUser,
            volumes: URL(filePath: "/Volumes"))
    }

    /// Whether the folder is there, on the expected drive if one is named. Writes nothing, so it works on a full drive.
    ///
    /// Returns the size of the drive and what is free on it. May wait for a drive, like `check`.
    public static func look(
        _ url: URL, on expected: Volume? = nil
    ) throws(FolderProblem) -> (bytes: Int64, freeBytes: Int64, volume: Volume) {
        let name = url.lastPathComponent
        if let drive = missingDrive(of: url.absoluteURL.standardized, volumes: URL(filePath: "/Volumes")) {
            throw FolderProblem(folder: name, kind: .driveMissing(drive))
        }
        guard let folder = realpath(url) else { throw FolderProblem(folder: name, code: errno) }
        let volume = try volume(of: folder, name: name)
        if let expected, expected.id != volume.id {
            throw FolderProblem(folder: name, kind: .otherDrive(expected: expected.name))
        }
        var system = statfs()
        guard statfs(folder.plainPath, &system) == 0 else { throw FolderProblem(folder: name, code: errno) }
        func bytes(_ blocks: UInt64) -> Int64 {
            let all = Int64(clamping: blocks).multipliedReportingOverflow(by: Int64(system.f_bsize))
            return all.overflow ? Int64.max : all.partialValue
        }
        return (bytes(system.f_blocks), bytes(system.f_bavail), volume)
    }

    /// Tests pass other places for the home folder and for drives.
    static func check(
        _ url: URL, needing bytes: Int64?, on expected: Volume?, home: URL, volumes: URL
    ) throws(FolderProblem) -> OutputFolder {
        guard url.isFileURL, url.path(percentEncoded: false).hasPrefix("/") else {
            throw FolderProblem(folder: url.lastPathComponent, kind: .notAFolder)
        }
        let name = url.lastPathComponent
        // `standardizedFileURL` would treat paths that exist differently from paths that don't.
        let wanted = url.absoluteURL.standardized
        // Without this, a missing drive would turn into a folder of the same name on the startup disk.
        if let drive = missingDrive(of: wanted, volumes: volumes) {
            throw FolderProblem(folder: name, kind: .driveMissing(drive))
        }

        let (parent, missing) = nearestFolder(to: wanted)
        guard let base = realpath(parent) else { throw FolderProblem(folder: name, code: errno) }
        let folder = missing.reduce(base) { $0.appending(path: $1, directoryHint: .isDirectory) }
        var info = stat()
        guard stat(base.plainPath, &info) == 0 else { throw FolderProblem(folder: name, code: errno) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw FolderProblem(folder: name, kind: .notAFolder) }

        let volume = try volume(of: base, name: name)
        if let expected, expected.id != volume.id {
            throw FolderProblem(folder: name, kind: .otherDrive(expected: expected.name))
        }
        try tryWriting(to: folder, creating: missing.count, name: name)

        // Read after writing, because the first use of a network drive may be what connects it.
        var system = statfs()
        guard statfs(base.plainPath, &system) == 0 else { throw FolderProblem(folder: name, code: errno) }
        let free = Int64(clamping: system.f_bavail).multipliedReportingOverflow(by: Int64(system.f_bsize))
        let freeBytes = free.overflow ? Int64.max : free.partialValue
        return OutputFolder(
            url: folder, exists: missing.isEmpty, freeBytes: freeBytes,
            hasRoom: bytes.map { $0 <= freeBytes },
            volume: volume, isTemporary: isTemporary(folder),
            syncedBy: syncService(folder, base: base, home: home))
    }

    /// The name of the drive in a path under `/Volumes`, if no drive is connected there.
    private static func missingDrive(of url: URL, volumes: URL) -> String? {
        let parts = url.pathComponents
        let root = volumes.absoluteURL.standardized.pathComponents
        guard parts.count > root.count, Array(parts[..<root.count]) == root else { return nil }
        let drive = parts[root.count]
        let mount = volumes.appending(path: drive)
        var info = stat()
        guard lstat(mount.plainPath, &info) == 0 else { return drive }
        // The startup disk is a symbolic link here.
        if info.st_mode & S_IFMT == S_IFLNK { return nil }
        var parent = stat()
        guard stat(volumes.plainPath, &parent) == 0 else { return drive }
        return info.st_dev == parent.st_dev ? drive : nil
    }

    /// The closest folder that exists, and the names that would have to be created in it.
    private static func nearestFolder(to url: URL) -> (URL, missing: [String]) {
        var current = url
        var missing: [String] = []
        var info = stat()
        while current.pathComponents.count > 1, lstat(current.plainPath, &info) != 0, errno == ENOENT {
            missing.insert(current.lastPathComponent, at: 0)
            current.deleteLastPathComponent()
        }
        return (current, missing)
    }

    private static func realpath(_ url: URL) -> URL? {
        guard let path = Darwin.realpath(url.plainPath, nil) else { return nil }
        defer { free(path) }
        return URL(filePath: String(cString: path), directoryHint: .isDirectory)
    }

    private static func tryWriting(to folder: URL, creating count: Int, name: String) throws(FolderProblem) {
        var created: [URL] = []
        defer { for folder in created.reversed() { rmdir(folder.plainPath) } }
        var folders = [folder]
        for _ in 0..<count { folders.insert(folders[0].deletingLastPathComponent(), at: 0) }
        for folder in folders.dropFirst(folders.count - count) {
            if mkdir(folder.plainPath, 0o777) == 0 {
                created.append(folder)
            } else if errno != EEXIST {
                throw FolderProblem(folder: name, code: errno)
            }
        }

        let file = folder.appending(path: ".bullpen-check-\(UUID().uuidString)")
        let descriptor = open(file.plainPath, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw FolderProblem(folder: name, code: errno) }
        defer {
            close(descriptor)
            unlink(file.plainPath)
        }
        // More than a file system keeps inside its own lists, so that a full drive is noticed.
        let data = [UInt8](repeating: 0xB5, count: 16_384)
        var back = [UInt8](repeating: 0, count: data.count)
        guard write(descriptor, data, data.count) == data.count, fsync(descriptor) == 0 else {
            throw FolderProblem(folder: name, code: errno == 0 ? ENOSPC : errno)
        }
        guard pread(descriptor, &back, back.count, 0) == back.count, back == data else {
            throw FolderProblem(folder: name, code: EIO)
        }
    }

    private static func volume(of folder: URL, name: String) throws(FolderProblem) -> Volume {
        var info = statfs()
        guard statfs(folder.plainPath, &info) == 0 else { throw FolderProblem(folder: name, code: errno) }
        let source = withUnsafeBytes(of: info.f_mntfromname) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        let keys: Set<URLResourceKey> = [
            .volumeUUIDStringKey, .volumeNameKey, .volumeIsInternalKey, .volumeIsRemovableKey,
            .volumeIsEjectableKey,
        ]
        let values = try? folder.resourceValues(forKeys: keys)
        let isNetwork = info.f_flags & UInt32(MNT_LOCAL) == 0
        let isRemovable =
            values?.volumeIsRemovable == true || values?.volumeIsEjectable == true
            || values?.volumeIsInternal == false
        return Volume(
            id: values?.volumeUUIDString ?? source, name: values?.volumeName ?? source, isNetwork: isNetwork,
            isRemovable: !isNetwork && isRemovable)
    }

    private static func isTemporary(_ folder: URL) -> Bool {
        var places = ["/private/tmp", "/private/var/tmp", "/private/var/folders"]
        if let own = realpath(FileManager.default.temporaryDirectory) { places.append(own.plainPath) }
        return places.contains { folder.isInside($0) }
    }

    private static func syncService(_ folder: URL, base: URL, home: URL) -> String? {
        let library = (realpath(home) ?? home).appending(path: "Library")
        let cloud = library.appending(path: "CloudStorage").plainPath
        if folder.isInside(cloud) {
            // Folders are named after the service and the account, such as `Service-name@example.com`.
            let parts = folder.pathComponents.dropFirst(URL(filePath: cloud).pathComponents.count)
            return parts.first.map { String($0.prefix { $0 != "-" }) } ?? "a cloud service"
        }
        // Desktop and Documents may be in iCloud Drive too. Only macOS knows.
        if folder.isInside(library.appending(path: "Mobile Documents").plainPath)
            || FileManager.default.isUbiquitousItem(at: base)
        {
            return "iCloud Drive"
        }
        return nil
    }
}

extension URL {
    fileprivate func isInside(_ folder: String) -> Bool {
        plainPath == folder || plainPath.hasPrefix(folder + "/")
    }
}

/// Why frames can't be saved in a folder.
public struct FolderProblem: Error, Hashable, Sendable, CustomStringConvertible {
    public enum Kind: Hashable, Sendable {
        /// No drive with this name is connected.
        case driveMissing(String)
        /// A drive is connected in the same place, but it isn't the one with this name that was used before.
        case otherDrive(expected: String)
        case notAFolder
        case noPermission
        case readOnly
        case full
        /// Something else went wrong. The text says what.
        case other(String)
    }

    /// The name of the folder, without its path.
    public var folder: String
    public var kind: Kind

    public init(folder: String, kind: Kind) {
        self.folder = folder
        self.kind = kind
    }

    init(folder: String, code: Int32) {
        let kind: Kind =
            switch code {
            case EACCES, EPERM: .noPermission
            case EROFS: .readOnly
            case ENOSPC, EDQUOT: .full
            case ENOTDIR: .notAFolder
            default: .other(systemReason(code))
            }
        self.init(folder: folder, kind: kind)
    }

    public var description: String {
        switch kind {
        case .driveMissing(let drive): "The drive \(drive) isn't connected"
        case .otherDrive(let drive): "\(folder) is on another drive than before. Connect \(drive)"
        case .notAFolder: "\(folder) isn't a folder"
        case .noPermission: "Bullpen doesn't have permission to save in \(folder)"
        case .readOnly: "\(folder) is on a read-only drive"
        case .full: "The drive with \(folder) is full"
        case .other(let reason): "Can't save in \(folder): \(reason)"
        }
    }
}
