import Foundation

/// Moves finished files from staging into the output folder, so that no crash can lose a frame or leave half of one.
///
/// **How a move works.** Every staged file is read in full and flushed to the disk. A record of the whole move is
/// written and flushed. Then each file moves in one step, the folders are flushed, and the record goes away. All files of
/// a frame belong to one record. From the moment it is on disk, `recover` can finish the move, because the new files are
/// known to be whole.
///
/// **Replacing.** The new file first moves into `.bullpen/replaced/<name>/`, then swaps places with the old one. The
/// output folder has the old or the new file at every moment, and the old one ends up where it is kept.
///
/// **Other file systems.** Without a way to swap (Mac OS Extended, exFAT, network drives), the old file moves away
/// before the new one moves in. A crash in between leaves neither in the output folder. Both are still in `.bullpen`, and
/// `recover` puts the new one in place. Without a way to move only onto a free name (exFAT, some network drives), an
/// empty file claims the name first. A crash can leave that empty file until `recover` runs.
///
/// Calls wait for the disk, and for each other if they use the same output folder.
public struct FramePlacer: Sendable {
    public let output: URL
    var moves = FileMoves()
    private var hidden: HiddenFolder { HiddenFolder(output: output) }

    /// The output folder must exist.
    public init(output: URL) {
        self.output = output
    }

    init(output: URL, moves: FileMoves) {
        self.output = output
        self.moves = moves
    }

    /// Files that are now in the output folder.
    public struct Placed: Hashable, Sendable {
        public var id: String
        /// Paths relative to the output folder.
        public var files: [String]
        /// The files that made room, if any did.
        public var replaced: ReplacedFrames?
    }

    /// Shorter than what a folder name may be, because the names of replaced frames add the time.
    private static func isUsable(_ id: String) -> Bool { HiddenFolder.isUsable(id: id, atMost: 150) }

    // MARK: Staging

    /// Creates the folder a frame is rendered into. `id` names the frame and must be unique in this output folder, such
    /// as `job12-frame95`, in at most 150 bytes. Files in subfolders end up in the same subfolders of the output folder.
    public func makeStagingFolder(for id: String) throws -> URL {
        guard Self.isUsable(id) else { throw PlacementProblem.badName(id) }
        try hidden.make(with: moves)
        if try moves.look(hidden.record(id)) != nil { throw PlacementProblem.interrupted(id) }
        let folder = hidden.staging.appending(path: id, directoryHint: .isDirectory)
        try moves.makeFolder(folder, isOwn: true)
        return folder
    }

    /// Deletes what a failed attempt left in staging. A frame that is being moved is refused.
    public func clearStagingFolder(for id: String) throws {
        guard Self.isUsable(id) else { throw PlacementProblem.badName(id) }
        guard try moves.look(hidden.root) != nil else { return }
        try hidden.withLock {
            if try moves.look(hidden.record(id)) != nil { throw PlacementProblem.interrupted(id) }
            try deleteStaging(id)
        }
    }

    /// The files staged for a frame, as paths relative to the output folder.
    public func staged(_ id: String) throws -> [String] {
        guard Self.isUsable(id) else { throw PlacementProblem.badName(id) }
        let folder = hidden.staging.appending(path: id, directoryHint: .isDirectory)
        guard try moves.look(folder)?.isFolder == true else { return [] }
        return try moves.files(under: folder).filter { $0 != Self.finishedMark }
    }

    /// When the staged files were saved. `FrameStamp` gives the same answer once they are placed.
    public func stamp(_ id: String) throws -> String? {
        FrameStamp.of(try staged(id), in: hidden.staging.appending(path: id, directoryHint: .isDirectory))
    }

    /// Identifies the staged files by their names and contents. `FrameDigest` gives the same answer once they are placed.
    public func digest(_ id: String) throws -> String {
        let folder = hidden.staging.appending(path: id, directoryHint: .isDirectory)
        let files = try staged(id)
        return try Result { () throws(FrameProblem) in try FrameDigest.of(files, in: folder) }
            .mapError(PlacementProblem.notWhole).get()
    }

    /// An empty file with this name in a staging folder says that the program saved every file of the frame. It only
    /// matters if the service was gone at that moment.
    public static let finishedMark = ".finished"

    /// Staged frames that were completely saved, although nobody was there to place them.
    ///
    /// - Parameter start: When the Mac started. Older files are left out, because a power failure can leave a file with
    ///   its full size and only a part of its contents.
    public func finished(since start: Date) throws -> [String] {
        guard try moves.look(hidden.staging)?.isFolder == true else { return [] }
        return try moves.names(in: hidden.staging).filter { id in
            guard Self.isUsable(id), try moves.look(hidden.record(id)) == nil else { return false }
            let folder = hidden.staging.appending(path: id, directoryHint: .isDirectory)
            guard try moves.look(folder.appending(path: Self.finishedMark))?.isFile == true else {
                return false
            }
            return try wasSaved(id, since: start)
        }
    }

    /// Whether there are staged files for this frame, all of them saved since the Mac started. Anything that
    /// isn't a regular file, such as a link, doesn't count as a frame.
    public func wasSaved(_ id: String, since start: Date) throws -> Bool {
        let folder = hidden.staging.appending(path: id, directoryHint: .isDirectory)
        let files: [String]
        do { files = try staged(id) } catch PlacementProblem.inTheWay { return false }
        return !files.isEmpty
            && files.allSatisfy { file in
                guard let stamp = FileBytes.Stamp(path: folder.appending(path: file).plainPath) else {
                    return false
                }
                return Double(stamp.changed) / 1e9 > start.timeIntervalSince1970
            }
    }

    /// Whether all of these are in the output folder. Throws when that can't be found out.
    public func arePlaced(_ files: [String]) throws -> Bool {
        try files.allSatisfy { try moves.look(output.appending(path: $0)) != nil }
    }

    /// Identifies the output folder itself, so that a drive that goes away shows. Throws when there is none.
    public func folderNumber() throws -> UInt64 {
        // Follows a link to a folder on another drive.
        var info = stat()
        guard stat(output.plainPath, &info) == 0 else {
            throw PlacementProblem.system(file: output.lastPathComponent, code: errno)
        }
        return info.st_ino
    }

    private func deleteStaging(_ id: String) throws {
        guard try moves.look(hidden.staging)?.isFolder == true else { return }
        let folder = hidden.staging.appending(path: id)
        guard try moves.look(folder) != nil else { return }
        try moves.delete(folder)
    }

    // MARK: Placing

    /// Checks every file in the staging folder of `id` and moves them all into the output folder.
    ///
    /// - Parameters:
    ///   - replacing: Whether someone asked to replace this frame. Without it, one existing file stops the whole move
    ///     with `PlacementProblem.exists`, and the new files stay in staging.
    ///   - size: The size every image must have, if it is known.
    ///   - now: Recorded with replaced files, so they can be deleted after some days.
    /// - Returns: What is in place now, and what the check found out about each file, by name.
    ///
    /// After any problem except `exists`, `notWhole` and `nothingStaged`, call `recover` once the drive is back.
    public func place(
        _ id: String, replacing: Bool = false, size: PixelSize? = nil, now: Date
    ) throws -> (placed: Placed, checks: [String: FrameFile]) {
        guard Self.isUsable(id) else { throw PlacementProblem.badName(id) }
        try hidden.make(with: moves)
        return try hidden.withLock {
            if try moves.look(hidden.record(id)) != nil { throw PlacementProblem.interrupted(id) }
            let folder = hidden.staging.appending(path: id, directoryHint: .isDirectory)
            let names = try staged(id)
            guard !names.isEmpty else { throw PlacementProblem.nothingStaged(id) }

            var checks: [String: FrameFile] = [:]
            var files: [MoveRecord.File] = []
            for name in names {
                guard HiddenFolder.isUsable(file: name) else { throw PlacementProblem.badName(name) }
                let (frame, inode) = try check(folder.appending(path: name), size: size)
                checks[name] = frame
                files.append(MoveRecord.File(name: name, inode: inode))
            }
            let existing = try names.filter { try moves.look(output.appending(path: $0)) != nil }
            guard replacing || existing.isEmpty else { throw PlacementProblem.exists(existing) }
            for name in existing { try requireFile(name) }
            for folder in Set(names.map { folder.appending(path: $0).deletingLastPathComponent() }) {
                try moves.flush(folder)
            }
            try moves.flush(hidden.staging)

            let abilities = try moves.abilities(in: hidden.root)
            let record = MoveRecord(
                id: id, date: now, source: "staging/\(id)",
                keep: replacing ? try freeName(for: id, now) : nil,
                files: files, canMoveExclusively: abilities.exclusive, canSwap: abilities.swap)
            let mark = folder.appending(path: Self.finishedMark)
            if try moves.look(mark) != nil { try moves.remove(mark) }
            return (try start(record), checks)
        }
    }

    /// Puts replaced files back. The files that took their place are kept in turn, so this can be undone the same way.
    ///
    /// Files that came with the replacement and had no earlier version leave the output folder too.
    public func restore(_ replaced: ReplacedFrames, now: Date) throws -> Placed {
        try hidden.make(with: moves)
        return try hidden.withLock {
            let name = replaced.name
            let folder = try ReplacedFrames.folder(name, in: hidden, with: moves)
            if try moves.look(hidden.record(replaced.id)) != nil {
                throw PlacementProblem.interrupted(replaced.id)
            }
            guard let old = MoveRecord.read(folder.appending(path: ReplacedFrames.recordName)) else {
                throw PlacementProblem.unknownRecord(name)
            }
            let files = try old.files.map { file in
                if try moves.look(output.appending(path: file.name)) != nil { try requireFile(file.name) }
                let kept = try moves.look(folder.appending(path: file.name))
                return MoveRecord.File(name: file.name, inode: kept?.inode)
            }
            guard files.contains(where: { $0.inode != nil }) else {
                throw PlacementProblem.nothingStaged(name)
            }
            let abilities = try moves.abilities(in: hidden.root)
            return try start(
                MoveRecord(
                    id: replaced.id, date: now, source: "replaced/\(name)",
                    keep: try freeName(for: replaced.id, now),
                    files: files, canMoveExclusively: abilities.exclusive, canSwap: abilities.swap))
        }
    }

    /// Reads a staged file, flushes it, and makes sure that the flushed file is the one that was read.
    private func check(_ url: URL, size: PixelSize?) throws -> (FrameFile, inode: UInt64) {
        func refuse(_ kind: FrameProblem.Kind) -> PlacementProblem {
            .notWhole(FrameProblem(file: url.lastPathComponent, kind: kind))
        }
        let (frame, stamp) = try Result { () throws(FrameProblem) in
            try FrameFile.readWithStamp(url, followingLinks: false)
        }.mapError(PlacementProblem.notWhole).get()
        if let size, let found = frame.size, found != size {
            throw refuse(.wrongSize(found: found, expected: size))
        }
        try moves.flush(url)
        guard FileBytes.Stamp(path: url.plainPath) == stamp else { throw refuse(.changing) }
        return (frame, stamp.inode)
    }

    private func requireFile(_ name: String) throws {
        guard try moves.look(output.appending(path: name))?.isFile != false else {
            throw PlacementProblem.inTheWay(name)
        }
    }

    /// A name for a new folder in `replaced`: the time in UTC, so that they sort by age, then the frame.
    private func freeName(for id: String, _ now: Date) throws -> String {
        let time = now.formatted(
            .verbatim(
                "\(year: .extended(minimumLength: 4))\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)",
                locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt,
                calendar: Calendar(identifier: .gregorian)))
        var name = "\(time)-\(id)"
        var count = 1
        while try moves.look(hidden.replaced.appending(path: name)) != nil {
            count += 1
            name = "\(time)-\(id)-\(count)"
        }
        return name
    }
}
