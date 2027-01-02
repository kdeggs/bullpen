import BullpenMac
import BullpenPrograms
import BullpenProtocol
import Darwin
import Foundation
import Synchronization

/// The plug-ins of this Bullpen, one folder for each in `plugins` of its home.
///
/// They are read anew every time, so nothing has to be kept in step with the files.
public final class PluginStore: Sendable {
    /// What a plug-in may have. Far more than a driver needs, and little enough to copy while somebody waits.
    struct Limits: Sendable {
        var bytes: Int64 = 500_000_000
        var files = 10_000
    }

    private let folder: URL
    private let limits: Limits
    private let patience: Duration
    /// Held while folders move, so that two plug-ins never get the same name.
    private let moving = Mutex(())
    /// Names of folders that aren't plug-ins yet, or not any more.
    private static let passing = ".passing-"
    static func isPassing(_ name: String) -> Bool { name.hasPrefix(passing) }

    init(folder: URL, limits: Limits = Limits(), patience: Duration = .seconds(120)) {
        self.folder = folder
        self.limits = limits
        self.patience = patience
        // Left by a service that ended in the middle.
        for name in names(all: true) where Self.isPassing(name) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    // MARK: Finding

    /// Every plug-in that can be used, by name.
    func all() -> [Plugin] {
        names().compactMap { try? Plugin(folder: place($0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The one that renders this command, if there is one.
    func plugin(for command: [String]) -> Plugin? { all().first { $0.takes(command) } }

    /// The one a job was added with.
    func plugin(named name: String) throws(NotThere) -> Plugin {
        if let found = all().first(where: { Self.isSame($0.name, name) }) { return found }
        guard let damaged = names().first(where: { Self.isSame($0, name) }) else {
            throw NotThere(
                sentence: "The plug-in \(name) isn't installed. This job continues once it is added again")
        }
        do throws(Plugin.Problem) { return try Plugin(folder: place(damaged)) } catch {
            throw NotThere(sentence: "The plug-in \(name) can't be used. \(error.sentence)")
        }
    }

    private func place(_ name: String) -> URL {
        folder.appending(path: name, directoryHint: .isDirectory)
    }

    private func names(all: Bool = false) -> [String] {
        let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        return (names ?? []).filter { all || !$0.hasPrefix(".") }.sorted()
    }

    /// Whatever their capitals. Most drives don't tell such folders apart either.
    static func isSame(_ one: String, _ other: String) -> Bool {
        one.compare(other, options: .caseInsensitive) == .orderedSame
    }

    // MARK: Adding

    /// What a folder would add, and which plug-in it would replace.
    func look(at path: String) async throws -> (plugin: Plugin, replaced: Plugin?) {
        try await onDrive(path) { [self] _ in
            let plugin = try Self.read(Self.source(path))
            return (plugin, try check(plugin))
        }
    }

    /// Copies a plug-in into its place, whole or not at all.
    ///
    /// - Parameters:
    ///   - replacing: Whether it may take the place of one with the same name.
    ///   - expecting: What somebody has agreed to.
    ///   - mayReplace: Asked right before an older version makes room. It throws if that can't be now.
    func add(
        _ path: String, replacing: Bool, expecting: PluginReport? = nil,
        mayReplace: @escaping @Sendable (Plugin) throws -> Void = { _ in }
    ) async throws -> (plugin: Plugin, replaced: Plugin?) {
        try await onDrive(path) { [self] commit in
            let source = try Self.source(path)
            // Says what is wrong before a large folder is copied for nothing.
            _ = try check(Self.read(source))
            let files = FileManager.default
            try files.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try checkPlace(of: source)
            let new = place(Self.passing + UUID().uuidString)
            defer { try? files.removeItem(at: new) }
            try copy(source, to: new)
            // The copy counts. Somebody may have changed the folder meanwhile.
            let plugin = try Self.read(new)
            if let expecting, !plugin.report.isSame(as: expecting) {
                throw Problem(
                    .notPossibleNow,
                    "The folder has changed since you looked at it. It holds \(plugin.name) \(plugin.version) now. Choose it again"
                )
            }
            return try moving.withLock { _ in
                let replaced = try check(plugin)
                let target = place(plugin.name)
                // Also one that can't be read any more.
                let old =
                    replaced?.folder ?? names().first { Self.isSame($0, plugin.name) }.map { place($0) }
                if let old {
                    guard replacing else {
                        let version = replaced.map { " \($0.version)" } ?? ""
                        throw Problem(
                            .notPossibleNow,
                            "\(plugin.name)\(version) is installed already. To replace it:  "
                                + "bullpen plugins add \(CommandLineText.quoted([path])) --replace")
                    }
                    if let replaced { try mayReplace(replaced) }
                    try commit()
                    // There is a whole plug-in in its place at every moment.
                    try Self.place(new, old, RENAME_SWAP)
                    // Its name may have other capitals now.
                    if old.lastPathComponent != target.lastPathComponent { try? Self.move(old, target, 0) }
                } else {
                    try commit()
                    try Self.place(new, target, RENAME_EXCL)
                }
                return (try Self.read(target), replaced)
            }
        }
    }

    /// Whether its names are free. Returns the older version that it would replace.
    private func check(_ plugin: Plugin) throws -> Plugin? {
        let others = all()
        for other in others where !Self.isSame(other.name, plugin.name) {
            if let program = plugin.programs.first(where: other.programs.contains) {
                throw Problem(
                    .badRequest,
                    "The plug-in \(other.name) already handles \(program). Remove that one first, or leave out \(program)"
                )
            }
        }
        return others.first { Self.isSame($0.name, plugin.name) }
    }

    private static func read(_ folder: URL) throws -> Plugin {
        do throws(Plugin.Problem) { return try Plugin(folder: folder) } catch {
            throw Problem(.badRequest, error.sentence)
        }
    }

    /// The folder itself, wherever the path leads.
    private static func source(_ path: String) throws -> URL {
        guard path.hasPrefix("/") else {
            throw Problem(.badRequest, "Use absolute folder paths starting with /")
        }
        var info = stat()
        guard stat(path, &info) == 0, let real = realpath(path) else {
            throw Problem(.badRequest, "\(path) can't be opened: \(String(cString: strerror(errno)))")
        }
        guard info.st_mode & S_IFMT == S_IFDIR else {
            throw Problem(
                .badRequest, "\(path) isn't a folder. Choose the folder that \(Plugin.fileName) is in")
        }
        return URL(filePath: real, directoryHint: .isDirectory)
    }

    /// A folder can't be copied into itself.
    private func checkPlace(of source: URL) throws {
        guard let real = Self.realpath(folder.path(percentEncoded: false)) else { return }
        let (own, other) = (real + "/", source.path(percentEncoded: false))
        guard !own.hasPrefix(other), !other.hasPrefix(own) else {
            throw Problem(.badRequest, "Choose a folder outside of the one that Bullpen keeps plug-ins in")
        }
    }

    // MARK: Removing

    /// - Parameter mayRemove: Asked right before it goes. It throws if that can't be now.
    func remove(_ name: String, mayRemove: (String) throws -> Void = { _ in }) throws -> Plugin? {
        try moving.withLock { _ in
            let plugin = all().first { Self.isSame($0.name, name) }
            // Also one that can't be read any more.
            guard
                let old = plugin?.folder ?? names().first(where: { Self.isSame($0, name) }).map({ place($0) })
            else { throw Problem(.badRequest, "There is no plug-in \"\(name)\"") }
            try mayRemove(plugin?.name ?? old.lastPathComponent)
            // In one step, so that no half of it is left if the rest goes wrong.
            let passing = place(Self.passing + UUID().uuidString)
            do throws(Unmoved) { try Self.move(old, passing, 0) } catch {
                throw Problem(
                    .notPossibleNow, "\(name) can't be removed: \(String(cString: strerror(error.code)))")
            }
            try? FileManager.default.removeItem(at: passing)
            return plugin
        }
    }

    // MARK: Files

    private func onDrive<Value: Sendable>(
        _ path: String, _ work: @escaping @Sendable (@Sendable () throws -> Void) throws -> Value
    ) async throws -> Value {
        let result = await DriveWork.shared.run(
            in: "Plug-in from \(path)", patience: patience, wait: .init(), committing: work)
        guard let result else {
            throw Problem(
                .notPossibleNow,
                "\(path) doesn't answer. macOS may be waiting for you to allow access to it")
        }
        return try result.get()
    }

    private struct Unmoved: Error { var code: Int32 }

    private static func move(_ from: URL, _ to: URL, _ how: Int32) throws(Unmoved) {
        guard renamex_np(from.path(percentEncoded: false), to.path(percentEncoded: false), UInt32(how)) == 0
        else { throw Unmoved(code: errno) }
    }

    private static func place(_ new: URL, _ target: URL, _ how: Int32) throws {
        do throws(Unmoved) { try move(new, target, how) } catch {
            throw failure(target.lastPathComponent, error.code)
        }
    }

    private static func failure(_ name: String, _ code: Int32 = errno) -> Problem {
        Problem(.notPossibleNow, "\(name) can't be copied: \(String(cString: strerror(code)))")
    }

    private static func realpath(_ path: String) -> String? {
        guard let real = Darwin.realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// Copies files, folders and links. Of the rights to a file, only whether it is a program stays, so that Bullpen can
    /// always delete its copy. What macOS noted about a download stays too.
    private func copy(_ source: URL, to target: URL) throws {
        var (bytes, count): (Int64, Int) = (0, 0)
        var links: [(name: String, path: String)] = []
        func copy(_ inside: String) throws {
            let (from, to) = (
                source.path(percentEncoded: false) + inside, target.path(percentEncoded: false) + inside
            )
            guard mkdir(to, 0o755) == 0 else { throw Self.failure(inside.isEmpty ? "The folder" : inside) }
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: from) } catch {
                throw Problem(.notPossibleNow, "The folder can't be read: \(error.localizedDescription)")
            }
            for name in names.sorted() {
                let part = (inside.isEmpty ? "" : inside + "/") + name
                let (old, new) = (
                    source.path(percentEncoded: false) + part, target.path(percentEncoded: false) + part
                )
                var info = stat()
                guard lstat(old, &info) == 0 else { throw Self.failure(part) }
                count += 1
                switch info.st_mode & S_IFMT {
                case S_IFDIR: try copy(part)
                case S_IFLNK:
                    let leadsTo = try FileManager.default.destinationOfSymbolicLink(atPath: old)
                    guard symlink(leadsTo, new) == 0 else { throw Self.failure(part) }
                    links.append((part, new))
                case S_IFREG:
                    bytes += info.st_size
                    try checkSize(bytes, count)
                    let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_NOFOLLOW)
                    guard copyfile(old, new, nil, flags) == 0,
                        chmod(new, info.st_mode & 0o100 != 0 ? 0o755 : 0o644) == 0
                    else { throw Self.failure(part) }
                default:
                    throw Problem(.badRequest, "\(part) is no file, folder or link, so it can't be copied")
                }
                try checkSize(bytes, count)
            }
        }
        try copy("")
        // In the copy, a link that leads out of the folder can't lead back into it.
        guard let root = Self.realpath(target.path(percentEncoded: false)) else {
            throw Self.failure("The folder")
        }
        for link in links {
            guard let end = Self.realpath(link.path), end == root || end.hasPrefix(root + "/") else {
                throw Problem(
                    .badRequest,
                    "\(link.name) is a link that leads out of the plug-in's folder, or to nothing. Copy the file itself into the folder"
                )
            }
        }
    }

    private func checkSize(_ bytes: Int64, _ count: Int) throws {
        guard bytes <= limits.bytes, count <= limits.files else {
            throw Problem(
                .badRequest,
                "A plug-in can have up to \(limits.files.formatted(.number.locale(.init(identifier: "en_US")))) files and "
                    + "\(limits.bytes / 1_000_000) MB. Leave out what the driver doesn't need")
        }
    }
}

/// Something that a job needs isn't there. The job waits, and looks again now and then.
struct NotThere: Error, Hashable {
    var sentence: String
}
