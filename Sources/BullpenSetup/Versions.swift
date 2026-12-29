import BullpenProtocol
import CryptoKit
import Foundation

/// Bullpen's own copies of the service, and the queue from before a new version touched it.
///
/// launchd always starts `program`, wherever the version came from. A new one is tried in these steps, and each of them
/// is a single rename, so a crash, a full disk or a power cut leaves either the state before it or the one after:
///
/// 1. `stage` copies the new version beside the one that runs.
/// 2. `saveQueue` copies the queue, together with the mark of the new version. From here on that version is on trial,
///    and starts no job.
/// 3. `swap` lets the two versions change places.
/// 4. `confirm` drops the version before and the copy of the queue. Or `undo` puts both back.
///
/// launchd can start `program` between any two steps, at the next login. So a service calls `settle` before it opens the
/// queue: only the version on trial leaves the copy alone.
public struct Versions: Sendable {
    let home: BullpenHome
    /// Called before every change to a file. A test stops everything there, as a power cut does.
    var beforeChange: @Sendable () throws -> Void = {}
    public init(home: BullpenHome) { self.home = home }

    public static let queueFiles = ["bullpen.sqlite", "bullpen.sqlite-wal", "bullpen.sqlite-shm"]
    /// The service, and what it brings along.
    private static let programs = ["bullpend", "macmon"]
    private static let mark = "version"
    /// Beside the mark, if no service was installed when the version came.
    private static let firstMark = "first"

    /// What launchd starts.
    private var program: URL { home.versions.appending(path: "program") }
    /// The new version before the swap, and the one before after it.
    private var other: URL { home.versions.appending(path: "program-other") }
    /// A whole copy of the queue. While it is there, a version is on trial.
    private var queue: URL { home.versions.appending(path: "queue") }
    private var unfinishedQueue: URL { home.versions.appending(path: "queue-new") }
    /// The same copy, once it is certain that it has to go back.
    private var returningQueue: URL { home.versions.appending(path: "queue-back") }
    private var trash: URL { home.versions.appending(path: "trash") }

    /// Every folder and every file this makes in `versions`.
    public static let folders = ["program", "program-other", "queue", "queue-new", "queue-back", "trash"]
    public static let files = programs + queueFiles + [mark, firstMark]

    public var executable: String { Self.path(program.appending(path: "bullpend")) }
    public var hasProgram: Bool { FileManager.default.isExecutableFile(atPath: executable) }

    /// Whether a service was ever installed here. A folder of this name alone says nothing, because it can be anybody's.
    public var isThere: Bool {
        Self.folders.contains { name in
            Self.files.contains { file in
                Self.exists(home.versions.appending(path: name).appending(path: file))
            }
        }
    }
    /// Whether nobody knows yet if the version that was installed last works.
    public var isOnTrial: Bool { Self.exists(queue) }
    /// Whether the queue isn't how it was before a version was tried, or may not be.
    var isUnsettled: Bool { isOnTrial || Self.exists(returningQueue) }

    /// Whether undoing the trial leaves no service, because there was none.
    var isFirst: Bool {
        [queue, returningQueue].contains { Self.exists($0.appending(path: Self.firstMark)) }
    }

    // MARK: Trying a version

    /// Copies a version from the place it was put to, which the next one overwrites.
    func stage(_ program: String) throws {
        let folder = URL(filePath: program).resolvingSymlinksInPath().deletingLastPathComponent()
        try makeFolder(home.versions)
        try discard(other)
        try copy(Self.programs, from: folder, to: other)
    }

    /// Whether the drive has room to copy the queue and to put it back.
    var hasRoom: Bool {
        let size = Self.queueFiles.reduce(Int64(0)) { sum, name in
            let file = URL(filePath: Self.path(home.folder.appending(path: name)))
            return sum + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        let folder = URL(filePath: home.path)
        guard
            let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
                .volumeAvailableCapacity
        else { return true }
        return Int64(free) > 2 * size + 10_000_000
    }

    /// Copies the queue. The service must have ended.
    ///
    /// - Parameter isFirst: Whether no service is installed.
    func saveQueue(isFirst: Bool = false) throws {
        try discard(unfinishedQueue)
        try copy(Self.queueFiles, from: home.folder, to: unfinishedQueue)
        let mark = try Self.digest(of: Self.path(other.appending(path: "bullpend")))
        try write(mark, to: unfinishedQueue.appending(path: Self.mark))
        if isFirst { try write("", to: unfinishedQueue.appending(path: Self.firstMark)) }
        try move(unfinishedQueue, to: queue)
    }

    func swap() throws {
        guard Self.exists(program) else { return try move(other, to: program) }
        try beforeChange()
        guard renamex_np(Self.path(other), Self.path(program), UInt32(RENAME_SWAP)) == 0 else {
            throw Self.failure("The new version can't take the place of the one before")
        }
    }

    /// The version on trial works.
    public func confirm() throws {
        try discard(queue)
        try discard(other)
    }

    // MARK: Going back

    /// What a service does before it opens the queue. If it isn't the version on trial, the trial never began or is over,
    /// and the queue goes back to how it was.
    ///
    /// - Returns: Whether the program that asks is on trial.
    public func settle(running program: String?) throws -> Bool {
        if isOnTrial, let program, isMarked(program) { return true }
        // Without a queue to put back, whatever else is there belongs to an install that is only getting ready.
        if isUnsettled { try goBack() }
        return false
    }

    /// Puts back the version before and the queue, from wherever the install stopped. The service must have ended.
    func undo() throws {
        // First the program, and then the queue. The other way around, launchd could start the one that doesn't work on
        // a queue without a copy.
        if isOnTrial, isMarked(executable) {
            if Self.exists(other) { try swap() } else { try discard(program) }
        }
        try goBack()
    }

    private func goBack() throws {
        if isOnTrial { try move(queue, to: returningQueue) }
        try putQueueBack()
        try discard(other)
    }

    /// Can stop anywhere, and starts over the next time.
    private func putQueueBack() throws {
        guard Self.exists(returningQueue) else { return }
        let files = FileManager.default
        func new(_ name: String) -> URL { home.folder.appending(path: name + ".new") }
        // A full disk stops it here, before anything has changed.
        for name in Self.queueFiles {
            try beforeChange()
            if Self.exists(new(name)) { try files.removeItem(at: new(name)) }
            let saved = returningQueue.appending(path: name)
            try beforeChange()
            if Self.exists(saved) { try files.copyItem(at: saved, to: new(name)) }
        }
        for name in Self.queueFiles {
            let target = home.folder.appending(path: name)
            try beforeChange()
            if Self.exists(target) { try files.removeItem(at: target) }
            try beforeChange()
            if Self.exists(new(name)) { try files.moveItem(at: new(name), to: target) }
        }
        try discard(returningQueue)
    }

    /// Whether this is the version on trial.
    private func isMarked(_ program: String) -> Bool {
        guard let mark = try? String(contentsOf: queue.appending(path: Self.mark), encoding: .utf8) else {
            return false
        }
        return (try? Self.digest(of: program)) == mark
    }

    // MARK: Files

    private func makeFolder(_ folder: URL) throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    /// Copies those of the files that are there into a new folder, and waits until they are on the drive.
    private func copy(_ names: [String], from source: URL, to folder: URL) throws {
        try makeFolder(folder)
        for name in names where Self.exists(source.appending(path: name)) {
            let copy = folder.appending(path: name)
            try beforeChange()
            try FileManager.default.copyItem(at: source.appending(path: name), to: copy)
            try settleOnDrive(copy)
        }
    }

    private func write(_ text: String, to file: URL) throws {
        try beforeChange()
        try Data(text.utf8).write(to: file)
        try settleOnDrive(file)
    }

    /// Waits until a power cut can't take it any more. What is on its way to the drive isn't enough.
    private func settleOnDrive(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        if fcntl(file.fileDescriptor, F_FULLFSYNC) != 0 { try file.synchronize() }
    }

    private func move(_ source: URL, to target: URL) throws {
        try beforeChange()
        guard rename(Self.path(source), Self.path(target)) == 0 else {
            throw Self.failure("\(Self.path(source)) can't be moved")
        }
    }

    /// Gone in one step, even if deleting the files then fails.
    private func discard(_ folder: URL) throws {
        try? FileManager.default.removeItem(at: trash)
        guard Self.exists(folder) else { return }
        try move(folder, to: trash)
        try? FileManager.default.removeItem(at: trash)
    }

    private static func digest(of program: String) throws -> String {
        SHA256.hash(data: try Data(contentsOf: URL(filePath: program))).map { String(format: "%02x", $0) }
            .joined()
    }
    private static func failure(_ words: String) -> ServiceAgent.Failure {
        .init(description: "\(words): \(String(cString: strerror(errno)))")
    }
    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: path(url)) }
    private static func path(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
