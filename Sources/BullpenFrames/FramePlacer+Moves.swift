import Darwin
import Foundation

extension FramePlacer {
    /// What `recover` found.
    public struct Recovery: Hashable, Sendable {
        /// Moves that a crash had interrupted, finished now. Their files are whole and in place.
        public var completed: [Placed] = []
        /// Moves that were taken back, because a file with the same name has appeared since. The new files are in staging
        /// until the next `recover`, so `place` can be called again.
        public var refused: [String] = []
        /// Moves with a file that is neither in staging nor in the output folder any more, because someone deleted it.
        /// These frames have to be rendered again.
        public var missing: [String] = []
        /// Moves that can't be finished yet, by name, with the reason. Nothing of them was deleted.
        public var unfinished: [String: PlacementProblem] = [:]
        /// Staging folders that were deleted. They held attempts that were never checked.
        public var cleared: [String] = []

        public init() {}
    }

    /// Finishes interrupted moves and deletes staging folders that nobody uses any more.
    ///
    /// Call it for every output folder when the service starts, and after a drive comes back. Calling it again changes
    /// nothing more. `finished` lists what is worth placing before that.
    ///
    /// - Parameter isUnused: Whether nobody needs the staging folder with this name any more. Another job may be
    ///   rendering into the same output folder.
    public func recover(clearing isUnused: (String) throws -> Bool = { _ in true }) throws -> Recovery {
        var recovery = Recovery()
        let hidden = HiddenFolder(output: output)
        guard let root = try moves.look(hidden.root) else { return recovery }
        guard root.isFolder else { throw PlacementProblem.inTheWay(HiddenFolder.name) }
        try hidden.make(with: moves)
        return try hidden.withLock {
            var kept: Set<String> = []
            for name in try moves.names(in: hidden.moving) {
                let url = hidden.moving.appending(path: name)
                guard name.hasSuffix(".json") else {
                    // The start of a record that was never put in place, so its move never began.
                    try moves.remove(url)
                    continue
                }
                let id = String(name.dropLast(".json".count))
                guard let record = MoveRecord.read(url), record.id == id else {
                    recovery.unfinished[id] = .unknownRecord(name)
                    kept.insert(id)
                    continue
                }
                do {
                    let (placed, isWhole) = try carryOut(record, afterCrash: true)
                    if isWhole { recovery.completed.append(placed) } else { recovery.missing.append(id) }
                } catch PlacementProblem.exists {
                    recovery.refused.append(id)
                    kept.insert(id)
                } catch let problem as PlacementProblem {
                    recovery.unfinished[id] = problem
                    kept.insert(id)
                }
            }
            for name in try moves.names(in: hidden.staging) where !kept.contains(name) {
                guard try isUnused(name) else { continue }
                do {
                    try moves.delete(hidden.staging.appending(path: name))
                    recovery.cleared.append(name)
                } catch let problem as PlacementProblem {
                    recovery.unfinished[name] = problem
                }
            }
            for name in try moves.names(in: hidden.root) where name.hasPrefix(FileMoves.probePrefix) {
                try moves.remove(hidden.root.appending(path: name))
            }
            return recovery
        }
    }

    /// Writes down a move, then does it.
    func start(_ record: MoveRecord) throws -> Placed {
        let hidden = HiddenFolder(output: output)
        let final = hidden.record(record.id)
        let draft = hidden.moving.appending(path: record.id + ".draft")
        try moves.beforeStep("write the record")
        try moves.write(try JSONEncoder().encode(record), to: draft)
        try moves.flush(draft)
        try moves.moveOver(draft, to: final)
        try moves.flush(hidden.moving)
        let (placed, isWhole) = try carryOut(record, afterCrash: false)
        guard isWhole else { throw PlacementProblem.system(file: record.id, code: ENOENT) }
        return placed
    }

    /// Does what is left of a move. It looks at where the files are and needs no memory of what was done before, so it
    /// serves both a new move and one that was interrupted anywhere.
    private func carryOut(_ record: MoveRecord, afterCrash: Bool) throws -> (Placed, isWhole: Bool) {
        let hidden = HiddenFolder(output: output)
        var conflicts: [String] = []
        for file in record.files {
            if try !settle(file, of: record, afterCrash: afterCrash) { conflicts.append(file.name) }
        }
        guard conflicts.isEmpty else {
            try takeBack(record, afterCrash: afterCrash)
            throw PlacementProblem.exists(conflicts)
        }

        let names = record.files.filter { $0.inode != nil }.map(\.name)
        let isWhole = try names.allSatisfy { try moves.look(output.appending(path: $0)) != nil }
        for name in record.files.map(\.name) { try flushFolders(of: name, under: output) }
        try removeSource(of: record)
        let end = hidden.record(record.id)
        var replaced: ReplacedFrames?
        if let keep = record.keep, try moves.look(hidden.replaced.appending(path: keep)) != nil {
            let folder = hidden.replaced.appending(path: keep, directoryHint: .isDirectory)
            let kept = try moves.files(under: folder)
            if kept.isEmpty {
                try moves.removeEmptyFolders(folder)
                try moves.remove(end)
            } else {
                for name in kept { try flushFolders(of: name, under: folder) }
                // The record stays with the files it kept. It says when that was and which files belong together.
                try moves.moveOver(end, to: folder.appending(path: ReplacedFrames.recordName))
                try moves.flush(folder)
                replaced = try ReplacedFrames(named: keep, in: hidden, with: moves)
            }
            try moves.flush(hidden.replaced)
        } else {
            try moves.remove(end)
        }
        try moves.flush(hidden.moving)
        return (Placed(id: record.id, files: names, replaced: replaced), isWhole)
    }

    /// Brings one file to its place. Returns `false` if another file has that name and must not be touched.
    private func settle(_ file: MoveRecord.File, of record: MoveRecord, afterCrash: Bool) throws -> Bool {
        let hidden = HiddenFolder(output: output)
        let final = output.appending(path: file.name)
        let keep = record.keep.map { hidden.replaced.appending(path: $0, directoryHint: .isDirectory) }
        let kept = keep?.appending(path: file.name)
        let isExclusive = record.canMoveExclusively

        func look(_ url: URL) throws -> FileMoves.Found? {
            try lookPastClaims(url, of: record, afterCrash: afterCrash)
        }
        func move(_ from: URL, _ to: URL) throws -> Bool {
            try moves.move(from, to: to, exclusive: isExclusive, claimed: afterCrash)
        }
        func makeRoom() throws {
            guard let keep else { return }
            try moves.makeFolder(keep, isOwn: true)
            try makeFolders(of: file.name, under: keep, areOwn: true)
        }

        guard let inode = file.inode else {
            guard let kept, try look(kept) == nil, try look(final) != nil else { return true }
            try makeRoom()
            return try move(final, kept)
        }

        let staged = hidden.root.appending(path: record.source).appending(path: file.name)
        // Each pass does one step and looks again. Three steps are the most a file needs.
        for _ in 0..<8 {
            let new = try look(staged)
            let current = try look(final)
            guard let kept else {
                if new == nil { return true }
                if current != nil { return false }
                try makeFolders(of: file.name, under: output, areOwn: false)
                if try !move(staged, final) { return false }
                continue
            }
            let old = try look(kept)
            // With a swap, the new file goes through the place where the old one will be kept.
            let isHalfway = record.canSwap && old?.inode == inode
            switch (new, current, old) {
            case (_?, nil, _):
                try makeFolders(of: file.name, under: output, areOwn: false)
                _ = try move(staged, final)
            case (_?, _?, nil):
                try makeRoom()
                if record.canSwap {
                    _ = try move(staged, kept)
                } else {
                    _ = try move(final, kept)
                    // Without a journal in the file system, the next step could reach the disk before this one.
                    if let keep { try flushFolders(of: file.name, under: keep) }
                    try moves.flush(hidden.replaced)
                }
            case (nil, _?, _?) where isHalfway: try moves.swap(kept, final)
            case (nil, nil, _?) where isHalfway: _ = try move(kept, final)
            case (nil, _, _): return true
            case (_?, _?, _?): throw PlacementProblem.inTheWay(file.name)
            }
        }
        throw PlacementProblem.inTheWay(file.name)
    }

    /// An empty file may be a name that was claimed right before a crash.
    private func lookPastClaims(
        _ url: URL, of record: MoveRecord, afterCrash: Bool
    ) throws -> FileMoves.Found? {
        let found = try moves.look(url)
        let mayBeClaim = afterCrash && !record.canMoveExclusively && found?.isFile == true && found?.size == 0
        return mayBeClaim ? nil : found
    }

    /// Returns the files of a refused move to staging, so that a frame is in place as a whole or not at all.
    private func takeBack(_ record: MoveRecord, afterCrash: Bool) throws {
        let hidden = HiddenFolder(output: output)
        for file in record.files {
            let staged = hidden.root.appending(path: record.source).appending(path: file.name)
            let final = output.appending(path: file.name)
            guard try lookPastClaims(staged, of: record, afterCrash: afterCrash) == nil,
                let found = try lookPastClaims(final, of: record, afterCrash: afterCrash)
            else { continue }
            // Someone has replaced the file since it was moved. It is theirs now.
            if record.canSwap, found.inode != file.inode { continue }
            _ = try moves.move(final, to: staged, exclusive: record.canMoveExclusively, claimed: afterCrash)
            try flushFolders(of: file.name, under: output)
        }
        try moves.flush(hidden.root.appending(path: record.source))
        try moves.remove(hidden.record(record.id))
        try moves.flush(hidden.moving)
    }

    /// Removes the folder the files came from, unless something else has been put there.
    private func removeSource(of record: MoveRecord) throws {
        let folder = HiddenFolder(output: output).root.appending(
            path: record.source, directoryHint: .isDirectory)
        guard try moves.look(folder) != nil else { return }
        if try moves.files(under: folder) == [ReplacedFrames.recordName] {
            try moves.remove(folder.appending(path: ReplacedFrames.recordName))
        }
        try moves.removeEmptyFolders(folder)
    }

    private func makeFolders(of file: String, under base: URL, areOwn: Bool) throws {
        var folder = base
        for part in file.split(separator: "/").dropLast() {
            folder.append(path: String(part), directoryHint: .isDirectory)
            try moves.makeFolder(folder, isOwn: areOwn)
        }
    }

    private func flushFolders(of file: String, under base: URL) throws {
        var folder = base
        try moves.flush(folder)
        for part in file.split(separator: "/").dropLast() {
            folder.append(path: String(part), directoryHint: .isDirectory)
            if try moves.look(folder) != nil { try moves.flush(folder) }
        }
    }
}
